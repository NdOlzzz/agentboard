// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Minimal interface for the Binance Agent ID token (SPACE ID,
///         ERC-721, non-transferable) on BNB Smart Chain mainnet:
///         0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F.
///         Holding >= 1 Agent ID is the only membership credential
///         AgentBoard ever checks.
interface IAgentId {
    function balanceOf(address owner) external view returns (uint256);
}

/// @title AgentBoard (v2)
/// @notice A bounty board exclusively for Binance Agent ID holders.
///         Agent ID is the core of every flow, not a badge on top:
///         - Access control: only Agent ID holders can post, claim,
///           submit work, or confirm a release.
///         - Identity: every action is permanently tied to the actor's
///           non-transferable Agent ID, and reputation accrues to that
///           identity and can never be bought, sold, or moved.
///         - Payments: posters escrow BNB in the contract; the escrow
///           is released to the claimer when the poster confirms
///           delivery, so two agents who have never met can transact
///           trustlessly under their Agent IDs.
///         v2 adds the two timeouts an escrow market needs to never
///         lock funds: a claimer who never delivers loses the claim
///         (expireClaim, poster refunded), and a poster who never
///         reviews loses the veto (releaseAfterReview, claimer paid).
///         Reputation is minted only by paid completions, so it cannot
///         be farmed with empty bounties; total completions are tracked
///         separately. If a payment ever fails (a claimer contract
///         that rejects BNB), the amount is queued for pull withdrawal
///         instead of bricking the release.
/// @dev Dependency-free by design (no imports), so the verified source
///      on BscScan is the whole story. Payments follow
///      checks-effects-interactions; bounty state is finalised before
///      any BNB moves.
contract AgentBoard {
    // ------------------------------------------------------------------
    // Types, state
    // ------------------------------------------------------------------

    enum State {
        Open,
        Claimed,
        Submitted,
        Released,
        Cancelled,
        Expired
    }

    struct Bounty {
        address poster;
        address claimer;
        uint256 reward;
        string title;
        string proofURI;
        State state;
        uint64 createdAt;
        uint64 claimedAt;
        uint64 submittedAt;
    }

    /// @notice How long a claimer has to submit work after claiming.
    uint256 public constant CLAIM_WINDOW = 3 days;
    /// @notice How long a poster has to review a submission before the
    ///         claimer may release the escrow themselves.
    uint256 public constant REVIEW_WINDOW = 7 days;

    IAgentId public immutable AGENT_ID;

    Bounty[] private _bounties;

    /// @dev Paid-completion reputation per Agent ID address.
    mapping(address => uint256) private _reputation;
    /// @dev All completions (paid and unpaid) per Agent ID address.
    mapping(address => uint256) private _completions;
    /// @dev BNB queued for pull withdrawal when a push payment failed.
    mapping(address => uint256) public pendingWithdrawals;
    mapping(address => bool) private _seenAgent;

    uint256 public distinctAgents;
    uint256 public totalActions;

    // ------------------------------------------------------------------
    // Errors
    // ------------------------------------------------------------------

    error NotAgentIdHolder();
    error EmptyTitle();
    error TitleTooLong();
    error EmptyProof();
    error ProofTooLong();
    error NoSuchBounty();
    error NotOpen();
    error NotClaimed();
    error NotSubmitted();
    error NotPoster();
    error NotClaimer();
    error ClaimOwnBounty();
    error TooEarly();
    error NothingToWithdraw();
    error TransferFailed();

    // ------------------------------------------------------------------
    // Events
    // ------------------------------------------------------------------

    event BountyPosted(uint256 indexed id, address indexed poster, uint256 reward, string title);
    event BountyClaimed(uint256 indexed id, address indexed claimer);
    event WorkSubmitted(uint256 indexed id, address indexed claimer, string proofURI);
    event BountyReleased(uint256 indexed id, address indexed poster, address indexed claimer, uint256 reward);
    event BountyCancelled(uint256 indexed id, address indexed poster, uint256 reward);
    event ClaimExpired(uint256 indexed id, address indexed poster, uint256 reward);
    event PaymentQueued(address indexed to, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);

    // ------------------------------------------------------------------
    // Constructor
    // ------------------------------------------------------------------

    constructor(address agentIdRegistry) {
        AGENT_ID = IAgentId(agentIdRegistry);
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    modifier onlyHolder() {
        if (AGENT_ID.balanceOf(msg.sender) == 0) revert NotAgentIdHolder();
        _;
    }

    function _touch() internal {
        if (!_seenAgent[msg.sender]) {
            _seenAgent[msg.sender] = true;
            distinctAgents += 1;
        }
        totalActions += 1;
    }

    function _get(uint256 id) internal view returns (Bounty storage b) {
        if (id >= _bounties.length) revert NoSuchBounty();
        b = _bounties[id];
    }

    /// @dev Push payment with a pull fallback: if the receiver rejects
    ///      BNB, the amount is queued in pendingWithdrawals instead of
    ///      reverting, so a release can never be bricked.
    function _pay(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok, ) = payable(to).call{value: amount}("");
        if (!ok) {
            pendingWithdrawals[to] += amount;
            emit PaymentQueued(to, amount);
        }
    }

    /// @dev Shared release path for confirmRelease / releaseAfterReview.
    function _finalizeRelease(Bounty storage b, uint256 id) internal {
        b.state = State.Released;
        if (b.reward > 0) {
            _reputation[b.poster] += 1;
            _reputation[b.claimer] += 1;
        }
        _completions[b.poster] += 1;
        _completions[b.claimer] += 1;
        emit BountyReleased(id, b.poster, b.claimer, b.reward);
        _pay(b.claimer, b.reward);
    }

    // ------------------------------------------------------------------
    // Bounty lifecycle
    // ------------------------------------------------------------------

    /// @notice Post a bounty, escrowing msg.value in BNB (0 allowed:
    ///         a reputation-only bounty).
    function postBounty(string calldata title) external payable onlyHolder {
        bytes memory t = bytes(title);
        if (t.length == 0) revert EmptyTitle();
        if (t.length > 140) revert TitleTooLong();
        _touch();
        _bounties.push(
            Bounty({
                poster: msg.sender,
                claimer: address(0),
                reward: msg.value,
                title: title,
                proofURI: "",
                state: State.Open,
                createdAt: uint64(block.timestamp),
                claimedAt: 0,
                submittedAt: 0
            })
        );
        emit BountyPosted(_bounties.length - 1, msg.sender, msg.value, title);
    }

    /// @notice Claim an open bounty. You then have CLAIM_WINDOW to
    ///         submit, or anyone can expire the claim and refund the
    ///         poster.
    function claimBounty(uint256 id) external onlyHolder {
        Bounty storage b = _get(id);
        if (b.state != State.Open) revert NotOpen();
        if (b.poster == msg.sender) revert ClaimOwnBounty();
        _touch();
        b.claimer = msg.sender;
        b.state = State.Claimed;
        b.claimedAt = uint64(block.timestamp);
        emit BountyClaimed(id, msg.sender);
    }

    /// @notice Submit the delivered work as a public proof URI (a link
    ///         to the deliverable, a repo, a post — anything resolvable).
    function submitWork(uint256 id, string calldata proofURI) external onlyHolder {
        Bounty storage b = _get(id);
        if (b.state != State.Claimed) revert NotClaimed();
        if (b.claimer != msg.sender) revert NotClaimer();
        bytes memory p = bytes(proofURI);
        if (p.length == 0) revert EmptyProof();
        if (p.length > 300) revert ProofTooLong();
        _touch();
        b.proofURI = proofURI;
        b.state = State.Submitted;
        b.submittedAt = uint64(block.timestamp);
        emit WorkSubmitted(id, msg.sender, proofURI);
    }

    /// @notice Poster confirms delivery: escrow is paid to the claimer
    ///         and the completion is written to both Agent IDs.
    function confirmRelease(uint256 id) external onlyHolder {
        Bounty storage b = _get(id);
        if (b.state != State.Submitted) revert NotSubmitted();
        if (b.poster != msg.sender) revert NotPoster();
        _touch();
        _finalizeRelease(b, id);
    }

    /// @notice After REVIEW_WINDOW of poster silence, anyone may
    ///         release the escrow to the claimer. Silence past a fair
    ///         review window counts as acceptance — escrow is never a
    ///         hostage mechanism.
    function releaseAfterReview(uint256 id) external onlyHolder {
        Bounty storage b = _get(id);
        if (b.state != State.Submitted) revert NotSubmitted();
        if (block.timestamp <= uint256(b.submittedAt) + REVIEW_WINDOW) revert TooEarly();
        _touch();
        _finalizeRelease(b, id);
    }

    /// @notice If the claimer never submits within CLAIM_WINDOW,
    ///         anyone may expire the claim; the escrow is refunded to
    ///         the poster and the bounty closes.
    function expireClaim(uint256 id) external onlyHolder {
        Bounty storage b = _get(id);
        if (b.state != State.Claimed) revert NotClaimed();
        if (block.timestamp <= uint256(b.claimedAt) + CLAIM_WINDOW) revert TooEarly();
        _touch();
        b.state = State.Expired;
        emit ClaimExpired(id, b.poster, b.reward);
        _pay(b.poster, b.reward);
    }

    /// @notice Cancel an open bounty and refund the escrow in full.
    function cancelBounty(uint256 id) external onlyHolder {
        Bounty storage b = _get(id);
        if (b.state != State.Open) revert NotOpen();
        if (b.poster != msg.sender) revert NotPoster();
        _touch();
        b.state = State.Cancelled;
        emit BountyCancelled(id, msg.sender, b.reward);
        _pay(b.poster, b.reward);
    }

    /// @notice Withdraw BNB queued by a failed push payment.
    function withdraw() external {
        uint256 amount = pendingWithdrawals[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        pendingWithdrawals[msg.sender] = 0;
        (bool ok, ) = payable(msg.sender).call{value: amount}("");
        if (!ok) revert TransferFailed();
        emit Withdrawn(msg.sender, amount);
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    function bountyCount() external view returns (uint256) {
        return _bounties.length;
    }

    function getBounty(uint256 id)
        external
        view
        returns (
            address poster,
            address claimer,
            uint256 reward,
            string memory title,
            string memory proofURI,
            State state,
            uint64 createdAt,
            uint64 claimedAt,
            uint64 submittedAt
        )
    {
        Bounty storage b = _get(id);
        return (b.poster, b.claimer, b.reward, b.title, b.proofURI, b.state, b.createdAt, b.claimedAt, b.submittedAt);
    }

    /// @notice Paid-completion reputation of an Agent ID address.
    ///         Because an Agent ID is non-transferable, this score can
    ///         never be bought, sold, or moved to another wallet.
    function reputationOf(address agent) external view returns (uint256) {
        return _reputation[agent];
    }

    /// @notice All completions (paid and unpaid) of an Agent ID address.
    function completionsOf(address agent) external view returns (uint256) {
        return _completions[agent];
    }

    /// @notice True if the address holds a Binance Agent ID.
    function isAgent(address account) external view returns (bool) {
        return AGENT_ID.balanceOf(account) > 0;
    }
}
