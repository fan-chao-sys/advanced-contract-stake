const { ethers, upgrades } = require("hardhat");

async function main() {
  //  部署获取到的MetaNode Token 地址
  const MetaNodeToken = "0xc41A713D08b3EA1a77dEd4e500b83a58beE95944";
  
  // 获取当前区块高度
  const provider = ethers.provider;
  const currentBlock = await provider.getBlockNumber();
  console.log("Current block number:", currentBlock);
  
  // 质押起始区块高度（当前区块 + 10，给部署一些缓冲时间）
  const startBlock = currentBlock + 10;
  // 质押结束的区块高度,sepolia 出块时间是12s,想要质押合约运行约1年(31536000秒),那么endBlock = startBlock + 31536000/12 = startBlock + 2628000
  // 这里设置为运行约1年
  const endBlock = startBlock + 2628000;
  // 每个区块奖励的MetaNode token的数量 (0.02 MetaNode per block)
  const MetaNodePerBlock = "20000000000000000";
  
  console.log("Deploying MetaNodeStake with parameters:");
  console.log("  MetaNodeToken:", MetaNodeToken);
  console.log("  StartBlock:", startBlock);
  console.log("  EndBlock:", endBlock);
  console.log("  MetaNodePerBlock:", MetaNodePerBlock);
  
  const Stake = await ethers.getContractFactory("MetaNodeStake");
  console.log("Deploying MetaNodeStake...");
  const s = await upgrades.deployProxy(
    Stake,
    [MetaNodeToken, startBlock, endBlock, MetaNodePerBlock],
    { initializer: "initialize" }
  );
  await s.waitForDeployment();
  console.log("MetaNodeStake deployed to:", await s.getAddress());
}

main();
