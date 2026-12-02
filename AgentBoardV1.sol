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

/// @title AgentBoard
/// @notice A bounty board exclusively for Binance Agent ID holders.
///         Agent ID is the core of every flow, not a badge on top:
///         - Access control: only Agent ID holders can post, claim,
///           submit work, or confirm a release.
///         - Identity: every action is permanently tied to the actor's
///           non-transferable Agent ID, and reputation accrues to that
///           identity and can never be bought, sold, or moved.
///         - Payments: posters escrow BNB in the contract; the escrow
///           is released to the claimer only when the poster confirms
///           delivery, so two agents who have never met can transact
///           trustlessly under their Agent IDs.
/// @dev Dependency-free by design (no imports), so the verified source
///      on BscScan is the whole story. Payments follow
///      checks-effects-interactions; bounty state is finalised before
///      any BNB moves.
contract AgentBoardV1 {
    // ------------------------------------------------------------------
    // Types
    // ------------------------------------------------------------------

    enum State {
        Open, // posted, waiting for a claimer
        Claimed, // an agent is working on it
        Submitted, // claimer delivered, waiting for poster confirmation
        Released, // poster confirmed, escrow paid out (terminal)
        Cancelled // poster withdrew before any claim (terminal)
    }

    struct Bounty {
        address poster;
        address claimer;
        uint256 reward; // escrowed BNB in wei (may be 0: reputation-only)
        string title;
        bytes32 proofHash; // claimer's delivery evidence hash
        State state;
        uint64 createdAt;
    }

    // ------------------------------------------------------------------
    // Storage
    // ------------------------------------------------------------------

    /// @notice The Agent ID registry this board trusts. On BNB Smart
    ///         Chain mainnet this is the SPACE ID Agent ID contract,
    ///         0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F.
    IAgentId public immutable AGENT_ID;

    constructor(address agentIdRegistry) {
        AGENT_ID = IAgentId(agentIdRegistry);
    }

    Bounty[] public bounties;

    /// @notice Completed bounties as poster / as claimer, per Agent ID
    ///         holder address. This is the reputation record: it only
    ///         grows through confirmed, escrow-settled work.
    mapping(address => uint256) public completedAsPoster;
    mapping(address => uint256) public completedAsClaimer;

    /// @notice Distinct Agent ID addresses that have ever acted here,
    ///         and the total number of gated actions. The hackathon's
    ///         30-holder bar is readable straight off the contract.
    mapping(address => bool) public hasInteracted;
    uint256 public distinctAgents;
    uint256 public totalActions;

    // ------------------------------------------------------------------
    // Errors
    // ------------------------------------------------------------------

    error NotAgentIdHolder();
    error EmptyTitle();
    error TitleTooLong();
    error BountyMissing();
    error WrongState();
    error NotPoster();
    error NotClaimer();
    error CannotClaimOwn();
    error TransferFailed();

    // ------------------------------------------------------------------
    // Events
    // ------------------------------------------------------------------

    event BountyPosted(
        uint256 indexed id,
        address indexed poster,
        uint256 reward,
        string title
    );
    event BountyClaimed(uint256 indexed id, address indexed claimer);
    event WorkSubmitted(
        uint256 indexed id,
        address indexed claimer,
        bytes32 proofHash
    );
    event BountyReleased(
        uint256 indexed id,
        address indexed poster,
        address indexed claimer,
        uint256 reward
    );
    event BountyCancelled(uint256 indexed id, address indexed poster);

    // ------------------------------------------------------------------
    // Gate
    // ------------------------------------------------------------------

    modifier onlyAgent() {
        if (AGENT_ID.balanceOf(msg.sender) == 0) revert NotAgentIdHolder();
        _;
    }

    function _countActor() internal {
        totalActions += 1;
        if (!hasInteracted[msg.sender]) {
            hasInteracted[msg.sender] = true;
            distinctAgents += 1;
        }
    }

    // ------------------------------------------------------------------
    // Core flows
    // ------------------------------------------------------------------

    /// @notice Post a bounty. Any BNB sent is escrowed by the contract
    ///         until release or cancellation. Zero-value bounties are
    ///         allowed: they trade purely on Agent ID reputation.
    function postBounty(string calldata title) external payable onlyAgent {
        if (bytes(title).length == 0) revert EmptyTitle();
        if (bytes(title).length > 140) revert TitleTooLong();
        uint256 id = bounties.length;
        bounties.push(
            Bounty({
                poster: msg.sender,
                claimer: address(0),
                reward: msg.value,
                title: title,
                proofHash: bytes32(0),
                state: State.Open,
                createdAt: uint64(block.timestamp)
            })
        );
        _countActor();
        emit BountyPosted(id, msg.sender, msg.value, title);
    }

    /// @notice Claim an open bounty. One claimer per bounty; the poster
    ///         cannot claim their own bounty.
    function claimBounty(uint256 id) external onlyAgent {
        Bounty storage b = _get(id);
        if (b.state != State.Open) revert WrongState();
        if (b.poster == msg.sender) revert CannotClaimOwn();
        b.claimer = msg.sender;
        b.state = State.Claimed;
        _countActor();
        emit BountyClaimed(id, msg.sender);
    }

    /// @notice Deliver work: the claimer pins a hash of the delivered
    ///         work (document, commit, file) as on-chain evidence.
    function submitWork(uint256 id, bytes32 proofHash) external onlyAgent {
        Bounty storage b = _get(id);
        if (b.state != State.Claimed) revert WrongState();
        if (b.claimer != msg.sender) revert NotClaimer();
        b.proofHash = proofHash;
        b.state = State.Submitted;
        _countActor();
        emit WorkSubmitted(id, msg.sender, proofHash);
    }

    /// @notice Confirm delivery: releases the escrow to the claimer and
    ///         writes one reputation point to both Agent IDs.
    function confirmRelease(uint256 id) external onlyAgent {
        Bounty storage b = _get(id);
        if (b.state != State.Submitted) revert WrongState();
        if (b.poster != msg.sender) revert NotPoster();
        address claimer = b.claimer;
        uint256 reward = b.reward;
        b.state = State.Released;
        b.reward = 0;
        completedAsPoster[msg.sender] += 1;
        completedAsClaimer[claimer] += 1;
        _countActor();
        emit BountyReleased(id, msg.sender, claimer, reward);
        if (reward > 0) {
            (bool ok, ) = payable(claimer).call{value: reward}("");
            if (!ok) revert TransferFailed();
        }
    }

    /// @notice Withdraw an unclaimed bounty and reclaim the escrow.
    function cancelBounty(uint256 id) external onlyAgent {
        Bounty storage b = _get(id);
        if (b.state != State.Open) revert WrongState();
        if (b.poster != msg.sender) revert NotPoster();
        uint256 reward = b.reward;
        b.state = State.Cancelled;
        b.reward = 0;
        _countActor();
        emit BountyCancelled(id, msg.sender);
        if (reward > 0) {
            (bool ok, ) = payable(msg.sender).call{value: reward}("");
            if (!ok) revert TransferFailed();
        }
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    function bountyCount() external view returns (uint256) {
        return bounties.length;
    }

    function getBounty(
        uint256 id
    )
        external
        view
        returns (
            address poster,
            address claimer,
            uint256 reward,
            string memory title,
            bytes32 proofHash,
            State state,
            uint64 createdAt
        )
    {
        Bounty storage b = _get(id);
        return (
            b.poster,
            b.claimer,
            b.reward,
            b.title,
            b.proofHash,
            b.state,
            b.createdAt
        );
    }

    /// @notice Total confirmed completions of one Agent ID holder —
    ///         the single-number reputation other dApps can read.
    function reputationOf(address agent) external view returns (uint256) {
        return completedAsPoster[agent] + completedAsClaimer[agent];
    }

    function _get(uint256 id) internal view returns (Bounty storage) {
        if (id >= bounties.length) revert BountyMissing();
        return bounties[id];
    }
}
