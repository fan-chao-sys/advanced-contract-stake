const { ethers, deployments, upgrades, parseEther } = require("hardhat")
const { expect } = require("chai")

// 描述：质押合约的测试套件
describe("stake test", async function () {
    // 定义测试所需的变量
    let admin, user1, user2, user3  // 四个签名者（账户）
    let erc20Contract, stakeProxyContract  // ERC20合约和质押代理合约实例
    
    // 定义常量
    const metaNodePerBlock = 100n  // 每个区块奖励的MetaNode代币数量（大整数类型）
    const blockHight = 10000  // 测试用的区块高度增量
    // const provider = new ethers.JsonRpcProvider("http://127.0.0.1:8545/")  // 可选的远程RPC提供者
    const provider = ethers.provider  // 使用Hardhat本地提供者
    // 解除质押的锁定区块数（用户解除质押后需要等待的区块数才能提取资金）
    const unstakeLockedBlocks = 10
    const zeroAddress = "0x0000000000000000000000000000000000000000"  // 零地址，用于ETH池标识

    // 测试用例1：部署合约
    it("deploy", async function () {
        // 获取签名者（账户）
        [a0, admin, user1, user2, user3] = await ethers.getSigners()
        
        // 部署 ERC20 合约（MetaNodeToken）
        const erc20 = await ethers.getContractFactory("MetaNodeToken")
        erc20Contract = await erc20.connect(admin).deploy()
        await erc20Contract.waitForDeployment()
        const erc20ddress = await erc20Contract.getAddress()
        console.log("erc20ddress::", erc20ddress)
        expect(erc20ddress).to.length.gt(0)  // 验证地址不为空

        // 获取当前区块高度
        const blockNumber = await provider.getBlockNumber()
        console.log("当前区块高度::", blockNumber)
        
        // 部署 MetaNodeStake 合约（使用UUPS可升级代理模式）
        const metaNodeStake = await ethers.getContractFactory("MetaNodeStake")
        stakeProxyContract = await upgrades.deployProxy(
            metaNodeStake.connect(admin), 
            [erc20ddress, blockNumber, blockNumber + blockHight, metaNodePerBlock], 
            { kind: "uups" }
        )
        await stakeProxyContract.waitForDeployment()
        const metaNodeStakeAddress = await stakeProxyContract.getAddress()
        console.log("metaNodeStakeContract::", metaNodeStakeAddress)
        expect(metaNodeStakeAddress).to.length.gt(0)  // 验证地址不为空
        
        // 部署后新增 ETH 质押池（使用零地址代表ETH）
        await stakeProxyContract.connect(admin).addPool(zeroAddress, 5, 1E15, unstakeLockedBlocks, false)
        const poolLength = await stakeProxyContract.poolLength()
        expect(poolLength).to.length.gt(0)  // 验证池子数量大于0
    })

    // 测试用例2：设置MetaNode代币地址
    it("setMetaNode", async () => {
        // 重新部署一个新的ERC20合约（仅为测试目的）
        const erc20 = await ethers.getContractFactory("MetaNodeToken")
        erc20Contract = await erc20.connect(admin).deploy()
        await erc20Contract.waitForDeployment()
        const erc20ddress = await erc20Contract.getAddress()

        // 调用合约的setMetaNode方法更新代币地址
        await stakeProxyContract.connect(admin).setMetaNode(erc20ddress)
        const newERC20 = await stakeProxyContract.MetaNode()
        expect(newERC20).to.eq(erc20ddress)  // 验证地址已更新
    })

    // 测试用例3：暂停提现功能
    it("pauseWithdraw", async () => {
        await stakeProxyContract.connect(admin).pauseWithdraw()
        const res = await stakeProxyContract.withdrawPaused()
        expect(res).to.true  // 验证提现已暂停
    })

    // 测试用例4：恢复提现功能
    it("unpauseWithdraw", async () => {
        await stakeProxyContract.connect(admin).unpauseWithdraw()
        const res = await stakeProxyContract.withdrawPaused()
        expect(res).to.false  // 验证提现已恢复
    })

    // 测试用例5：暂停奖励领取功能
    it("pauseClaim", async () => {
        await stakeProxyContract.connect(admin).pauseClaim()
        const res = await stakeProxyContract.claimPaused()
        expect(res).to.true  // 验证奖励领取已暂停
    })

    // 测试用例6：恢复奖励领取功能
    it("unpauseClaim", async () => {
        await stakeProxyContract.connect(admin).unpauseClaim()
        const res = await stakeProxyContract.claimPaused()
        expect(res).to.false  // 验证奖励领取已恢复
    })

    // 测试用例7：设置起始区块
    it("setStartBlock", async () => {
        // 获取当前区块高度作为起始区块
        const blockNumber = await provider.getBlockNumber()
        const startBlock = blockNumber
        await stakeProxyContract.connect(admin).setStartBlock(startBlock)
        const res = await stakeProxyContract.startBlock()
        expect(res).to.eq(startBlock)  // 验证起始区块已设置
    })

    // 测试用例8：设置结束区块
    it("setEndBlock", async () => {
        const startBlock = await stakeProxyContract.startBlock()
        const endBlock = startBlock + 100n  // 结束区块比起始区块高100个块
        await stakeProxyContract.connect(admin).setEndBlock(endBlock)
        const res = await stakeProxyContract.endBlock()
        expect(res).to.eq(endBlock)  // 验证结束区块已设置
    })

    // 测试用例9：添加新的质押池
    it("addPool", async () => {
        // 获取ERC20代币地址
        const tokenAddress = await erc20Contract.getAddress()
        // 质押池的权重，影响奖励分配
        const poolWeight = 10
        // 最小质押金额（1个代币，精度18位）
        const minDepositAmount = BigInt(1E18)
        const withUpdate = false  // 是否在添加池子时更新奖励
        await stakeProxyContract.connect(admin).addPool(tokenAddress, poolWeight, minDepositAmount, unstakeLockedBlocks, withUpdate)
        const poolLength = await stakeProxyContract.poolLength()
        expect(poolLength).to.length.gt(1)  // 验证池子数量已增加
    })

    // 测试用例10：更新质押池参数
    it("updatePool", async () => {
        // 更新池子0的最小质押金额和锁定区块数
        await stakeProxyContract.connect(admin).updatePool(0, 1E15, 10)
        // 设置池子0的权重并更新奖励
        await stakeProxyContract.connect(admin).setPoolWeight(0, 20, true)
    })

    // 测试用例11：计算两个区块之间的奖励乘数
    it("getMultiplier", async () => {
        // 获取起始区块
        const fromBlock = await stakeProxyContract.startBlock()
        const toBlock = fromBlock + 10n  // 计算10个区块的奖励
        const mul = await stakeProxyContract.getMultiplier(fromBlock, toBlock)
        // 验证乘数计算正确（每个区块奖励 × 区块差）
        expect(mul).to.eq(metaNodePerBlock * (toBlock - fromBlock))
    })

    // 测试用例12：用户进行质押操作
    it("deposit", async () => {
        // user1 质押 10 ETH
        await stakeProxyContract.connect(user1).depositETH({ value: ethers.parseEther("10") })
        // user2 质押 20 ETH
        await stakeProxyContract.connect(user2).depositETH({ value: ethers.parseEther("20") })

        // user3 质押 200 个ERC20代币
        // 首先给user3转账1000个代币
        await erc20Contract.connect(admin).transfer(user3.address, ethers.parseEther("1000"))
        const proxyAddress = await stakeProxyContract.getAddress()
        // 授权质押合约使用200个代币
        await erc20Contract.connect(user3).approve(proxyAddress, ethers.parseEther("200"))
        // 在池子1（ERC20池）质押200个代币
        await stakeProxyContract.connect(user3).deposit(1, ethers.parseEther("200"))

        // 验证各用户的质押余额
        const user1Stake = await stakeProxyContract.stakingBalance(0, user1.address)
        const user2Stake = await stakeProxyContract.stakingBalance(0, user2.address)
        const user3Stake = await stakeProxyContract.stakingBalance(1, user3.address)
        expect(user1Stake).to.eq(BigInt(10E18))
        expect(user2Stake).to.eq(BigInt(20E18))
        expect(user3Stake).to.eq(BigInt(200E18))
    })

    // 测试用例13：用户解除部分质押
    it("unstake", async () => {
        // user1 解除2 ETH质押
        await stakeProxyContract.connect(user1).unstake(0, ethers.parseEther("2"))
        // user2 解除2 ETH质押
        await stakeProxyContract.connect(user2).unstake(0, ethers.parseEther("2"))
        // user3 解除10个ERC20代币质押
        await stakeProxyContract.connect(user3).unstake(1, ethers.parseEther("10"))

        // 验证解除质押后的余额
        const user1Stake = await stakeProxyContract.stakingBalance(0, user1.address)
        const user2Stake = await stakeProxyContract.stakingBalance(0, user2.address)
        const user3Stake = await stakeProxyContract.stakingBalance(1, user3.address)
        expect(user1Stake).to.eq(BigInt(8E18))
        expect(user2Stake).to.eq(BigInt(18E18))
        expect(user3Stake).to.eq(BigInt(190E18))

        // 更新所有池子的奖励信息
        await stakeProxyContract.massUpdatePools()
    })

    // 测试用例14：用户提取已解除质押的资金
    it("withdraw", async () => {
        console.log(user1.address)

        // 记录提取前的余额
        const user1BalanceBefore = await provider.getBalance(user1.address)
        const user2BalanceBefore = await provider.getBalance(user2.address)
        const user3BalanceBefore = await erc20Contract.balanceOf(user3.address)
        console.log("user1BalanceBefore::", user1BalanceBefore)
        console.log("user2BalanceBefore::", user2BalanceBefore)
        console.log("user3BalanceBefore::", user3BalanceBefore)

        // 跳过锁定区块（模拟区块时间流逝）
        for (let i = 0; i < unstakeLockedBlocks; i++) {
            await provider.send("evm_mine", []);  // 挖一个新区块
        }

        // 各用户提取资金
        await stakeProxyContract.connect(user1).withdraw(0)
        await stakeProxyContract.connect(user2).withdraw(0)
        await stakeProxyContract.connect(user3).withdraw(1)

        // 记录提取后的余额（立即记录，可能包含未确认的交易）
        const user1Balance = await provider.getBalance(user1.address)
        const user2Balance = await provider.getBalance(user2.address)
        const user3Balance = await erc20Contract.balanceOf(user3.address)
        console.log("user1Balance::", user1Balance)
        console.log("user2Balance::", user2Balance)
        console.log("user3Balance::", user3Balance)
        
        // 注释：跳过8个区块使ETH转账生效（但已被注释掉）
        // for (let i = 0; i < 8; i++) {
        //     await provider.send("evm_mine", []);
        // }
        
        // 再次记录余额（确认交易已生效）
        const user1BalanceAfter = await provider.getBalance(user1.address)
        const user2BalanceAfter = await provider.getBalance(user2.address)
        const user3BalanceAfter = await erc20Contract.balanceOf(user3.address)
        console.log("user1BalanceAfter::", user1BalanceAfter)
        console.log("user2BalanceAfter::", user2BalanceAfter)
        console.log("user3BalanceAfter::", user3BalanceAfter)

        // 验证余额变化
        // ETH余额比较：因为有gas消耗，所以不完全等于2 ETH，但在1.9-2 ETH之间
        expect(user1BalanceAfter - user1BalanceBefore).to.lt(BigInt(2E18)).gt(BigInt(1.9E18))
        expect(user2BalanceAfter - user2BalanceBefore).to.lt(BigInt(2E18)).gt(BigInt(1.9E18))
        // ERC20代币余额变化应正好是10个代币
        expect(user3BalanceAfter - user3BalanceBefore).to.eq(BigInt(10E18))
    })
})