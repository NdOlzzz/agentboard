// Deploy AgentBoard to BNB Smart Chain mainnet from the agent wallet.
// The keypair is read at runtime and never printed.
import fs from 'node:fs';
import { ethers } from 'ethers';

const REGISTRY = '0x60B9262456dE011F7d15a54CdD8c48bAaa8B022F';
const walletFile = JSON.parse(
  fs.readFileSync('/home/hatch/workspace/ai-trading/agent-wallet.json', 'utf8')
);
const pk = walletFile.privateKey || walletFile.key;
if (!pk) { console.error('no key in wallet file'); process.exit(1); }

const provider = new ethers.JsonRpcProvider('https://bsc-dataseed.binance.org');
const wallet = new ethers.Wallet(pk, provider);
console.log('deployer:', wallet.address);
const bal = await provider.getBalance(wallet.address);
console.log('balance:', ethers.formatEther(bal), 'BNB');

const artifact = JSON.parse(fs.readFileSync('build/AgentBoard.json', 'utf8'));
const factory = new ethers.ContractFactory(artifact.abi, artifact.evm.bytecode.object, wallet);
const gasPrice = await provider.send('eth_gasPrice', []);
const contract = await factory.deploy(REGISTRY, { gasPrice: BigInt(gasPrice) });
console.log('deploy tx:', contract.deploymentTransaction().hash);
await contract.waitForDeployment();
const addr = await contract.getAddress();
console.log('AgentBoard deployed at:', addr);
console.log('AGENT_ID registry set to:', await contract.AGENT_ID());
console.log('bountyCount:', (await contract.bountyCount()).toString());
// Gate proof against the REAL registry: the deployer holds no Agent ID,
// so a simulated post must revert with NotAgentIdHolder.
try {
  await contract.postBounty.staticCall('gate check');
  console.log('UNEXPECTED: non-holder post did not revert');
} catch (e) {
  console.log('gate check vs real registry: reverts as expected (', (e.message || '').slice(0, 60), ')');
}
fs.writeFileSync('deployment.json', JSON.stringify({
  contract: addr,
  deployTx: contract.deploymentTransaction().hash,
  registry: REGISTRY,
  deployer: wallet.address,
  chain: 'bsc-mainnet-56',
}, null, 1));
console.log('saved deployment.json');
