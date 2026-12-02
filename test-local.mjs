// Local verification for AgentBoard v2: compile with solc, deploy
// MockAgentId + AgentBoard to an in-process ganache chain, and exercise
// every flow including both timeouts and the anti-farm reputation rule.
import fs from 'node:fs';
import solc from 'solc';
import ganache from 'ganache';
import { ethers } from 'ethers';

function compile(file) {
  const input = {
    language: 'Solidity',
    sources: { [file]: { content: fs.readFileSync(`contracts/${file}`, 'utf8') } },
    settings: {
      optimizer: { enabled: true, runs: 200 },
      outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object'] } },
    },
  };
  const out = JSON.parse(solc.compile(JSON.stringify(input)));
  if (out.errors) {
    for (const e of out.errors) {
      if (e.severity === 'error') throw new Error(e.formattedMessage);
    }
  }
  const name = file.replace('.sol', '');
  return out.contracts[file][name];
}

const boardArt = compile('AgentBoard.sol');
const mockArt = compile('MockAgentId.sol');
fs.mkdirSync('build', { recursive: true });
fs.writeFileSync('build/AgentBoard.json', JSON.stringify(boardArt, null, 1));
fs.writeFileSync('build/MockAgentId.json', JSON.stringify(mockArt, null, 1));
console.log('compiled ok | AgentBoard bytecode bytes:', boardArt.evm.bytecode.object.length / 2);

const provider = new ethers.BrowserProvider(ganache.provider());
const raw = async (a) => BigInt(await provider.send('eth_getBalance', [a, 'latest']));
const [deployer, alice, bob, carol] = await Promise.all([0, 1, 2, 3].map((i) => provider.getSigner(i)));

const mock = await new ethers.ContractFactory(mockArt.abi, mockArt.evm.bytecode.object, deployer).deploy();
await mock.waitForDeployment();
const board = await new ethers.ContractFactory(boardArt.abi, boardArt.evm.bytecode.object, deployer).deploy(await mock.getAddress());
await board.waitForDeployment();
const boardAddr = await board.getAddress();
console.log('deployed | mock:', await mock.getAddress(), '| board:', boardAddr);

const A = board.connect(alice);
const B = board.connect(bob);
const C = board.connect(carol);
const expectRevert = async (p, label) => {
  try { await p; console.log('FAIL: did not revert:', label); process.exitCode = 1; }
  catch { console.log('reverts as expected:', label); }
};

// Gate: non-holder cannot post.
await expectRevert(A.postBounty('nope'), 'non-holder post');
await mock.mint(await alice.getAddress());
await mock.mint(await bob.getAddress());
await mock.mint(await carol.getAddress());

// Paid flow: post 0.01, claim, submit (string URI), confirm, escrow moves.
await A.postBounty('Translate my agent card', { value: ethers.parseEther('0.01') });
await expectRevert(A.claimBounty(0), 'claim own bounty');
await B.claimBounty(0);
await B.submitWork(0, 'https://example.org/deliverable/1');
const bobBefore = await raw(await bob.getAddress());
await A.confirmRelease(0);
const bobAfter = await raw(await bob.getAddress());
console.log('paid release ok:', bobAfter - bobBefore === ethers.parseEther('0.01'), '| board bal:', ethers.formatEther(await raw(boardAddr)));
console.log('rep after PAID completion | alice:', (await board.reputationOf(await alice.getAddress())).toString(), '| bob:', (await board.reputationOf(await bob.getAddress())).toString());

// Free flow: 0-value completion counts completions but NOT reputation.
await A.postBounty('Say gm in the group', { value: 0 });
await B.claimBounty(1);
await B.submitWork(1, 'https://example.org/gm-proof');
await A.confirmRelease(1);
console.log('rep after FREE completion (must stay 1/1) | alice:', (await board.reputationOf(await alice.getAddress())).toString(), '| bob:', (await board.reputationOf(await bob.getAddress())).toString());
console.log('completions (must be 2/2) | alice:', (await board.completionsOf(await alice.getAddress())).toString(), '| bob:', (await board.completionsOf(await bob.getAddress())).toString());

// Timeout 1: claimer ghosts -> expireClaim refunds the poster.
await A.postBounty('Ghosted task', { value: ethers.parseEther('0.005') });
await B.claimBounty(2);
await expectRevert(A.expireClaim(2), 'expire before window');
await provider.send('evm_increaseTime', [3 * 24 * 3600 + 10]);
await provider.send('evm_mine', []);
const aliceBefore = await raw(await alice.getAddress());
await C.expireClaim(2); // permissionless: a third holder triggers it
const aliceAfter = await raw(await alice.getAddress());
console.log('expire refund ok:', aliceAfter - aliceBefore === ethers.parseEther('0.005'), '| state(5=Expired):', (await board.getBounty(2)).state.toString());

// Timeout 2: poster silent after submission -> releaseAfterReview pays claimer.
await A.postBounty('Silent poster task', { value: ethers.parseEther('0.004') });
await B.claimBounty(3);
await B.submitWork(3, 'https://example.org/work/3');
await expectRevert(B.releaseAfterReview(3), 'release before review window');
// NOTE: ganache evm_increaseTime is relative to real now, while
// submittedAt already sits +3d in the future from the first jump —
// jump 10d so chain time passes submittedAt + REVIEW_WINDOW (7d).
await provider.send('evm_increaseTime', [10 * 24 * 3600 + 20]);
await provider.send('evm_mine', []);
const bob2Before = await raw(await bob.getAddress());
// Explicit gasLimit: ganache's eth_estimateGas ignores the pending
// evm_increaseTime offset and would spuriously revert TooEarly; the
// real tx mines in a block that carries the offset.
await B.releaseAfterReview(3, { gasLimit: 300000 });
const bob2After = await raw(await bob.getAddress());
console.log('review-timeout release ok:', bob2After - bob2Before > ethers.parseEther('0.0039'), '| state(3=Released):', (await board.getBounty(3)).state.toString());

// Cancel path still refunds exactly.
await A.postBounty('Cancel me', { value: ethers.parseEther('0.002') });
const aB = await raw(await alice.getAddress());
const rc = await (await A.cancelBounty(4)).wait();
const aA = await raw(await alice.getAddress());
console.log('cancel refund ok:', aA - aB + rc.gasUsed * rc.gasPrice === ethers.parseEther('0.002'));

const b0 = await board.getBounty(0);
console.log('final | distinctAgents:', (await board.distinctAgents()).toString(), '| totalActions:', (await board.totalActions()).toString(), '| bounties:', (await board.bountyCount()).toString());
console.log('bounty0 state (3=Released):', b0.state.toString(), '| proofURI:', b0.proofURI);
console.log('ALL V2 LOCAL TESTS DONE');
