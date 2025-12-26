// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;  // 指定Solidity编译器版本，要求0.8.20及以上

// 导入OpenZeppelin标准库 - ERC20代币相关
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";  // ERC20代币接口标准
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";  // 安全的ERC20转账库，防止非标准代币转账失败
import "@openzeppelin/contracts/utils/Address.sol";  // 地址工具库，用于地址类型检查
import "@openzeppelin/contracts/utils/math/Math.sol";  // 数学工具库，提供安全的数学运算方法

// 导入OpenZeppelin可升级合约库 - 支持合约升级和权限管理
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";  // 可升级合约初始化基类
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";  // UUPS代理模式，允许合约升级【技术重点：UUPS模式】
import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";  // 基于角色的访问控制，支持权限管理
import "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";  // 可暂停功能，紧急情况下可暂停合约操作

// 合约声明：MetaNodeStake质押合约
// 继承多个OpenZeppelin基类，实现可升级、可暂停、权限控制等功能
contract MetaNodeStake is
    Initializable,  // 初始化基类，确保initialize函数只执行一次
    UUPSUpgradeable,  // UUPS升级基类，允许管理员升级合约实现【技术重点】
    PausableUpgradeable,  // 可暂停基类，提供暂停/恢复功能
    AccessControlUpgradeable  // 访问控制基类，提供基于角色的权限管理
{
    using SafeERC20 for IERC20;  // 为IERC20类型扩展SafeERC20方法，安全转账
    using Address for address;  // 为address类型扩展Address库方法
    using Math for uint256;     // 为uint256类型扩展Math库方法，提供tryMul/tryDiv等安全运算【技术重点：防止溢出】

    bytes32 public constant ADMIN_ROLE = keccak256("admin_role");       // 管理员角色标识符，用于权限控制
    bytes32 public constant UPGRADE_ROLE = keccak256("upgrade_role");  // 升级角色标识符，只有此角色可以升级合约【技术重点：角色分离】
    uint256 public constant ETH_PID = 0;                                // ETH资金池ID常量，第一个池子固定为ETH池

    /*
    * 【奖励计算公式】（用戶投入代币数 × 池中没代币应的token - 用户已领取的token = 用户剩余待领取的代币token总奖励量）
    *  pending MetaNode = (user.stAmount * pool.accMetaNodePerST) - user.finishedMetaNode
    */
    struct Pool {
        address stTokenAddress;     // 质押代币合约地址，address(0)表示ETH池
        uint256 poolWeight;         // 资金池权重，用于按权重分配总奖励
        uint256 lastRewardBlock;    // 上次分配奖励的区块号，用于计算待分配奖励
        uint256 accMetaNodePerST;   // 累计每单位质押代币应得的MetaNode数量（放大1e18倍）【技术重点：精度处理】
        uint256 stTokenAmount;      // 资金池中质押代币总数量
        uint256 minDepositAmount;   // 最小质押金额限制，防止小额质押
        uint256 unstakeLockedBlocks;  // 解质押锁定期（区块数），防止即时提取【技术重点：时间锁机制】
    }

    // 记录用户解质押请求结构体
    struct UnstakeRequest {
        uint256 amount;             // 用户取消质押的代币数量，要取出多少个 token
        uint256 unlockBlocks;       // 解质押解锁的区块高度，只有达到此高度才能提取
    }

    // 用户存储结构体
    struct User {
        uint256 stAmount;          // 用户在当前池子的质押代币数量
        uint256 finishedMetaNode;  // 用户已领取的MetaNode数量
        uint256 pendingMetaNode;   // 用户待领取的MetaNode数量（在unstake时累积）
        UnstakeRequest[] requests;  // 取消质押的记录，解质押请求列表，支持多个解质押请求
    }

    uint256 public startBlock;          // 质押开始区块高度，在此之前不分配奖励
    uint256 public endBlock;            // 质押结束区块高度，在此之后不再分配新奖励
    uint256 public MetaNodePerBlock;    // 每个区块分配的MetaNode奖励数量
    bool public withdrawPaused;         // 是否暂停提现功能，紧急情况下可暂停
    bool public claimPaused;            // 是否暂停领取奖励功能，紧急情况下可暂停
    IERC20 public MetaNode;             // MetaNode奖励代币合约地址
    uint256 public totalPoolWeight;     // 所有资金池的权重总和，用于计算各池分配比例
    Pool[] public pool;                 // 资金池数组，存储所有质押池信息
    mapping(uint256 => mapping(address => User)) public user; // 嵌套映射：资金池ID => 用户地址 => 用户质押信息

    event SetMetaNode(IERC20 indexed MetaNode);         // 设置MetaNode代币地址事件
    event PauseWithdraw();                              // 暂停提现事件
    event UnpauseWithdraw();                            // 恢复提现事件
    event PauseClaim();                                 // 暂停领取事件
    event UnpauseClaim();                               // 恢复领取事件
    event SetStartBlock(uint256 indexed startBlock);    // 设置开始区块事件
    event SetEndBlock(uint256 indexed endBlock);        // 设置结束区块事件
    event SetMetaNodePerBlock(uint256 indexed MetaNodePerBlock);  // 设置每区块奖励数量事件
    event Deposit(address indexed user, uint256 indexed poolId, uint256 amount);  // 质押事件
    event AddPool(                    // 添加新资金池事件
        address indexed stTokenAddress,                 // 质押代币地址（可索引）
        uint256 indexed poolWeight,                     // 池子权重（可索引）
        uint256 indexed lastRewardBlock,                // 最后奖励区块（可索引）
        uint256 minDepositAmount,                       // 最小质押数量
        uint256 unstakeLockedBlocks                     // 解质押锁定区块数
    );  
    event UpdatePoolInfo(             // 更新资金池信息事件
        uint256 indexed poolId,                         // 资金池ID（可索引）
        uint256 indexed minDepositAmount,               // 最小质押数量（可索引）
        uint256 indexed unstakeLockedBlocks             // 解质押锁定区块数（可索引）
    );  
    event SetPoolWeight(              // 设置资金池权重事件
        uint256 indexed poolId,                         // 资金池ID（可索引）
        uint256 indexed poolWeight,                     // 池子权重（可索引）
        uint256 totalPoolWeight                         // 总权重
    );  
    event UpdatePool(                 // 更新资金池奖励事件
        uint256 indexed poolId,                         // 资金池ID（可索引）
        uint256 indexed lastRewardBlock,                // 最后奖励区块（可索引）
        uint256 totalMetaNode                           // 总MetaNode奖励
    );  
    event RequestUnstake(            // 请求解质押事件
        address indexed user,                           // 用户地址（可索引）
        uint256 indexed poolId,                         // 资金池ID（可索引）
        uint256 amount                                  // 解质押数量
    );  
    event Withdraw(                 // 提取代币事件
        address indexed user,                           // 用户地址（可索引）
        uint256 indexed poolId,                         // 资金池ID（可索引）
        uint256 amount,                                 // 提取数量
        uint256 indexed blockNumber                     // 区块号（可索引）
    );  
    event Claim(                    // 领取奖励事件
        address indexed user,                           // 用户地址（可索引）
        uint256 indexed poolId,                         // 资金池ID（可索引）
        uint256 MetaNodeReward                          // MetaNode奖励数量
    );  

    modifier checkPid(uint256 _pid) {
        require(_pid < pool.length, "invalid pid");  // 检查资金池ID是否有效，防止数组越界
        _;  // 执行被修饰的函数
    }
    modifier whenNotClaimPaused() {
        require(!claimPaused, "claim is paused");  // 检查领取功能是否未暂停
        _;  // 执行被修饰的函数
    }
    modifier whenNotWithdrawPaused() {
        require(!withdrawPaused, "withdraw is paused");  // 检查提现功能是否未暂停
        _;  // 执行被修饰的函数
    }

    /**
     * initialize函数只能执行一次，由initializer修饰符保证
     */
    function initialize(
        IERC20 _MetaNode,                            // MetaNode代币合约地址
        uint256 _startBlock,                         // 质押开始区块高度
        uint256 _endBlock,                           // 质押结束区块高度
        uint256 _MetaNodePerBlock                    // 每个区块的MetaNode奖励数量
    ) public initializer {                           // initializer修饰符确保只初始化一次
        require(
            _startBlock <= _endBlock && _MetaNodePerBlock > 0,
            "invalid parameters"
        );                                           // 参数校验：开始区块必须小于等于结束区块，且每区块奖励必须大于0

        __AccessControl_init();                     // 初始化访问控制模块
        __UUPSUpgradeable_init();                   // 初始化UUPS升级模块
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender); // 授予部署者默认管理员角色
        _grantRole(UPGRADE_ROLE, msg.sender);       // 授予部署者升级角色
        _grantRole(ADMIN_ROLE, msg.sender);         // 授予部署者管理员角色

        setMetaNode(_MetaNode);                     // 设置MetaNode代币地址

        startBlock = _startBlock;                   // 设置开始区块
        endBlock = _endBlock;                       // 设置结束区块
        MetaNodePerBlock = _MetaNodePerBlock;       // 设置每区块奖励数量
    }

    /**
     * 设置MetaNode代币地址，仅管理员可调用
     */
    function setMetaNode(IERC20 _MetaNode) public onlyRole(ADMIN_ROLE) {  // 仅ADMIN_ROLE角色可调用
        MetaNode = _MetaNode;        // 更新MetaNode代币地址
        emit SetMetaNode(MetaNode);  // 触发事件，记录代币地址变更
    }

    /**
     * 暂停提现功能，紧急情况下使用，仅管理员可调用
     */
    function pauseWithdraw() public onlyRole(ADMIN_ROLE) {
        require(!withdrawPaused, "withdraw has been already paused");  // 检查是否已暂停，避免重复操作
        withdrawPaused = true;  // 设置提现暂停标志为true
        emit PauseWithdraw();  // 触发暂停提现事件
    }

    /**
     * 恢复提现功能，仅管理员可调用
     */
    function unpauseWithdraw() public onlyRole(ADMIN_ROLE) {
        require(withdrawPaused, "withdraw has been already unpaused");  // 检查是否已恢复，避免重复操作
        withdrawPaused = false;  // 设置提现暂停标志为false
        emit UnpauseWithdraw();  // 触发恢复提现事件
    }

    /**
     * 暂停领取奖励功能，紧急情况下使用，仅管理员可调用
     */
    function pauseClaim() public onlyRole(ADMIN_ROLE) {
        require(!claimPaused, "claim has been already paused");  // 检查是否已暂停，避免重复操作
        claimPaused = true;  // 设置领取暂停标志为true
        emit PauseClaim();  // 触发暂停领取事件
    }

    /**
     * 恢复领取奖励功能，仅管理员可调用
     */
    function unpauseClaim() public onlyRole(ADMIN_ROLE) {
        require(claimPaused, "claim has been already unpaused");  // 检查是否已恢复，避免重复操作
        claimPaused = false;  // 设置领取暂停标志为false
        emit UnpauseClaim();  // 触发恢复领取事件
    }

    /**
     * 更新质押开始区块，仅管理员可调用
     */
    function setStartBlock(uint256 _startBlock) public onlyRole(ADMIN_ROLE) {
        require(
            _startBlock <= endBlock,
            "start block must be smaller than end block"
        );          // 校验：开始区块必须小于等于结束区块
        startBlock = _startBlock;  // 更新开始区块
        emit SetStartBlock(_startBlock);  // 触发事件
    }

    /**
     * 更新质押结束区块，仅管理员可调用
     */
    function setEndBlock(uint256 _endBlock) public onlyRole(ADMIN_ROLE) {
        require(
            startBlock <= _endBlock,
            "start block must be smaller than end block"
        );  // 校验：开始区块必须小于等于结束区块
        endBlock = _endBlock;  // 更新结束区块
        emit SetEndBlock(_endBlock);  // 触发事件
    }

    /**
     * 更新每个区块的MetaNode奖励数量，仅管理员可调用
     */
    function setMetaNodePerBlock(
        uint256 _MetaNodePerBlock  // 新的每区块奖励数量
    ) public onlyRole(ADMIN_ROLE) {
        require(_MetaNodePerBlock > 0, "invalid parameter");  // 校验：奖励数量必须大于0
        MetaNodePerBlock = _MetaNodePerBlock;  // 更新每区块奖励数量
        emit SetMetaNodePerBlock(_MetaNodePerBlock);  // 触发事件
    }

    /**
     * 添加新质押资金池，仅管理员可调用
     * 【重要警告】不要重复添加相同的质押代币，否则奖励分配会出错
     */
    function addPool(
        address _stTokenAddress,            // 质押代币地址，address(0)表示ETH
        uint256 _poolWeight,                // 资金池权重，用于分配奖励
        uint256 _minDepositAmount,          // 最小质押数量
        uint256 _unstakeLockedBlocks,       // 解质押锁定区块数
        bool _withUpdate                    // 是否在添加前更新所有池子
    ) public onlyRole(ADMIN_ROLE) {
        // 【技术重点】第一个池子必须是ETH池，后续池子不能是ETH
        if (pool.length > 0) {      // 如果已有池子
            require(                    // 非第一个池子不能使用ETH地址
                _stTokenAddress != address(0x0),
                "invalid staking token address"
            );                      
        } else {                    // 如果是第一个池子
            require(                    // 第一个池子必须是ETH地址
                _stTokenAddress == address(0x0),
                "invalid staking token address"
            );  
        }
        require(_unstakeLockedBlocks > 0, "invalid withdraw locked blocks");    // 解质押锁定区块数必须大于0
        require(block.number < endBlock, "Already ended");                      // 必须在结束区块前添加池子

        if (_withUpdate) {      // 如果需要更新
            massUpdatePools();  // 更新所有池子的奖励状态
        }

        uint256 lastRewardBlock = block.number > startBlock ? block.number : startBlock; // 如果当前区块大于开始区块，使用当前区块 否则使用开始区块
        totalPoolWeight = totalPoolWeight + _poolWeight;  // 累加总权重

        pool.push(  // 将新池子添加到数组
            Pool({
                stTokenAddress: _stTokenAddress,            // 质押代币地址
                poolWeight: _poolWeight,                    // 池子权重
                lastRewardBlock: lastRewardBlock,           // 最后奖励区块
                accMetaNodePerST: 0,                        // 初始累计奖励为0
                stTokenAmount: 0,                           // 初始质押数量为0
                minDepositAmount: _minDepositAmount,        // 最小质押数量
                unstakeLockedBlocks: _unstakeLockedBlocks   // 解质押锁定区块数
            })
        );

        emit AddPool(  // 触发添加池子事件
            _stTokenAddress,
            _poolWeight,
            lastRewardBlock,
            _minDepositAmount,
            _unstakeLockedBlocks
        );
    }

    /**
     * 更新指定资金池的信息（最小质押数量和解质押锁定区块数），仅管理员可调用
     * 【注意】此函数名与公共函数updatePool重名，但参数不同，属于函数重载
     */
    function updatePool(
        uint256 _pid,                   // 资金池ID
        uint256 _minDepositAmount,      // 新的最小质押数量
        uint256 _unstakeLockedBlocks    // 新的解质押锁定区块数
    ) public onlyRole(ADMIN_ROLE) checkPid(_pid) {                      // 管理员权限 + 池ID校验
        pool[_pid].minDepositAmount = _minDepositAmount;                // 更新最小质押数量
        pool[_pid].unstakeLockedBlocks = _unstakeLockedBlocks;          // 更新解质押锁定区块数

        emit UpdatePoolInfo(_pid, _minDepositAmount, _unstakeLockedBlocks);  // 触发更新事件
    }

    /**
     * 更新指定资金池的权重，仅管理员可调用
     * 【技术重点】权重变更会影响奖励分配，需要更新总权重
     */
    function setPoolWeight(
        uint256 _pid,           // 资金池ID
        uint256 _poolWeight,    // 新的池子权重
        bool _withUpdate        // 是否在更新前先更新所有池子
    ) public onlyRole(ADMIN_ROLE) checkPid(_pid) {
        require(_poolWeight > 0, "invalid pool weight");  // 校验：权重必须大于0

        if (_withUpdate) {      // 如果需要更新
            massUpdatePools();  // 先更新所有池子的奖励状态
        }

        totalPoolWeight = totalPoolWeight - pool[_pid].poolWeight + _poolWeight;  // 更新总权重：减去旧权重，加上新权重
        pool[_pid].poolWeight = _poolWeight;  // 更新池子权重

        emit SetPoolWeight(_pid, _poolWeight, totalPoolWeight);  // 触发设置权重事件
    }

    /**
     * 获取资金池数量
     */
    function poolLength() external view returns (uint256) {  // view函数，不修改状态
        return pool.length;  // 返回资金池数组长度
    }

    /**
     * 计算指定区块范围内的奖励倍数（左闭右开区间）
     * 【技术重点】区间计算，考虑开始和结束区块限制
     */
    function getMultiplier(
        uint256 _from,      // 起始区块号（包含）
        uint256 _to         // 结束区块号（不包含）
    ) public view returns (uint256 multiplier) {    // 返回奖励倍数
        require(_from <= _to, "invalid block");     // 校验：起始区块必须小于等于结束区块
        if (_from < startBlock) {                   // 如果起始区块小于开始区块
            _from = startBlock;                     // 使用开始区块作为起始
        }
        if (_to > endBlock) {                       // 如果结束区块大于结束区块
            _to = endBlock;                         // 使用结束区块作为结束
        }
        require(_from <= _to, "end block must be greater than start block");  // 再次校验区间有效性
        bool success;                               // 溢出检查标志
        (success, multiplier) = (_to - _from).tryMul(MetaNodePerBlock);       // 计算区块差乘以每区块奖励，使用tryMul防止溢出【技术重点：溢出保护】
        require(success, "multiplier overflow");    // 如果溢出则回滚
    }

    /**
     * 获取用户在指定资金池中待领取的MetaNode数量（当前区块）
     */
    function pendingMetaNode(
        uint256 _pid,  // 资金池ID
        address _user  // 用户地址
    ) external view checkPid(_pid) returns (uint256) {                   // view函数，不修改状态
        return pendingMetaNodeByBlockNumber(_pid, _user, block.number);  // 调用带区块号的函数，使用当前区块
    }

    /**
     * 获取用户在指定资金池中指定区块号的待领取MetaNode数量
     * 【技术重点】奖励计算公式：pending = (stAmount * accMetaNodePerST / 1e18) - finishedMetaNode + pendingMetaNode
     */
    function pendingMetaNodeByBlockNumber(
        uint256 _pid,  // 资金池ID
        address _user,  // 用户地址
        uint256 _blockNumber  // 查询的区块号
    ) public view checkPid(_pid) returns (uint256) {
        Pool storage pool_ = pool[_pid];                    // 获取资金池信息（storage引用，节省gas）
        User storage user_ = user[_pid][_user];             // 获取用户信息（storage引用）
        uint256 accMetaNodePerST = pool_.accMetaNodePerST;  // 当前累计每单位质押代币的MetaNode
        uint256 stSupply = pool_.stTokenAmount;             // 资金池总质押数量

        if (_blockNumber > pool_.lastRewardBlock && stSupply != 0) {        // 如果查询区块大于最后奖励区块且池子有质押
            uint256 multiplier = getMultiplier(                             // 计算区块范围内的奖励倍数
                pool_.lastRewardBlock,                                      // 从最后奖励区块开始
                _blockNumber                                                // 到查询区块
            );
            uint256 MetaNodeForPool = (multiplier * pool_.poolWeight) /totalPoolWeight;      // 计算该池子应得的MetaNode：总奖励 * 池子权重 / 总权重
            accMetaNodePerST = accMetaNodePerST + (MetaNodeForPool * (1 ether)) / stSupply;  // 更新累计值：加上新产生的MetaNode，按总质押量分配【技术重点：精度放大1e18倍】
        }   

        return
            (user_.stAmount * accMetaNodePerST) /
            (1 ether) -  // 用户应得的总MetaNode = 质押数量 * 累计每单位奖励 / 1e18
            user_.finishedMetaNode +  // 减去已完成的MetaNode
            user_.pendingMetaNode;  // 加上待领取的MetaNode（unstake时累积的）
    }

    /**
     * 获取用户在指定资金池中的质押数量
     */
    function stakingBalance(
        uint256 _pid,  // 资金池ID
        address _user  // 用户地址
    ) external view checkPid(_pid) returns (uint256) {
        return user[_pid][_user].stAmount;  // 返回用户质押数量
    }

    /**
     * 获取用户的提取信息，包括总请求数量和可提取数量
     * 【技术重点】遍历解质押请求列表，区分已解锁和未解锁的请求
     */
    function withdrawAmount(
        uint256 _pid,  // 资金池ID
        address _user  // 用户地址
    )
        public
        view
        checkPid(_pid)
        returns (uint256 requestAmount, uint256 pendingWithdrawAmount)  // 返回总请求数量和可提取数量
    {
        User storage user_ = user[_pid][_user];  // 获取用户信息

        for (uint256 i = 0; i < user_.requests.length; i++) {  // 遍历所有解质押请求
            if (user_.requests[i].unlockBlocks <= block.number) {  // 如果请求已解锁（解锁区块 <= 当前区块）
                pendingWithdrawAmount =
                    pendingWithdrawAmount +
                    user_.requests[i].amount;  // 累加可提取数量
            }
            requestAmount = requestAmount + user_.requests[i].amount;  // 累加总请求数量（包括未解锁的）
        }
    }

    /**
     * DeFi 挖矿池的奖励计算逻辑，核心是按区块计算池子应得的奖励，并更新单位质押代币的累计奖励
     * 【技术重点】核心奖励计算逻辑：按权重分配奖励，按质押量分配每单位奖励
     */
    function updatePool(uint256 _pid) public checkPid(_pid) {  // 公共函数，任何人都可以调用
        Pool storage pool_ = pool[_pid];              // 获取资金池信息

        if (block.number <= pool_.lastRewardBlock) {  // 如果当前区块小于等于最后奖励区块
            return;                                   // 无需更新，直接返回
        }

        // 计算从最后奖励区块到当前区块的奖励倍数，乘以池子权重
        (bool success1, uint256 totalMetaNode) = getMultiplier(
            pool_.lastRewardBlock,                      // 从最后奖励区块开始
            block.number                                // 到当前区块
        ).tryMul(pool_.poolWeight);                     // 乘以池子权重，得到该池子应得的总MetaNode
        require(success1, "overflow");                  // 检查溢出

                                                        // 按总权重分配，得到该池子实际应得的MetaNode
        (success1, totalMetaNode) = totalMetaNode.tryDiv(totalPoolWeight);  // 除以总权重
        require(success1, "overflow");                  // 检查溢出

        uint256 stSupply = pool_.stTokenAmount;         // 获取池子总质押数量
        if (stSupply > 0) {                             // 如果池子有质押
                                                        // 将MetaNode数量放大1e18倍，用于精度计算
            (bool success2, uint256 totalMetaNode_) = totalMetaNode.tryMul(1 ether); // 放大1e18倍
            require(success2, "overflow");              // 检查溢出

                                                        // 按总质押量分配，得到每单位质押代币应得的MetaNode增量
            (success2, totalMetaNode_) = totalMetaNode_.tryDiv(stSupply);  // 除以总质押量
            require(success2, "overflow");              // 检查溢出

                                                        // 累加到累计值中
            (bool success3, uint256 accMetaNodePerST) = pool_
                .accMetaNodePerST
                .tryAdd(totalMetaNode_);                // 累加增量
            require(success3, "overflow");              // 检查溢出
            pool_.accMetaNodePerST = accMetaNodePerST;  // 更新累计值
        }

        pool_.lastRewardBlock = block.number;           // 更新最后奖励区块为当前区块

        emit UpdatePool(_pid, pool_.lastRewardBlock, totalMetaNode);  // 触发更新事件
    }

    /**
     * 批量更新所有资金池的奖励变量
     * 【警告】gas消耗较大，池子多时需谨慎使用
     */
    function massUpdatePools() public {
        uint256 length = pool.length;                 // 获取资金池数量
        for (uint256 pid = 0; pid < length; pid++) {  // 遍历所有资金池
            updatePool(pid);  // 更新每个池子
        }
    }

    /**
     * 质押ETH获取MetaNode奖励
     * 【技术重点】使用payable修饰符接收ETH，whenNotPaused确保合约未暂停
     */
    function depositETH() public payable whenNotPaused {  // payable函数可接收ETH，whenNotPaused确保未暂停
        Pool storage pool_ = pool[ETH_PID];  // 获取ETH池（ID为0）
        require(
            pool_.stTokenAddress == address(0x0),
            "invalid staking token address"
        );  // 校验：ETH池的代币地址必须是0x0

        uint256 _amount = msg.value;  // 获取发送的ETH数量
        require(
            _amount >= pool_.minDepositAmount,
            "deposit amount is too small"
        );  // 校验：质押数量必须大于等于最小质押数量

        _deposit(ETH_PID, _amount);  // 调用内部质押函数
    }

    /**
     * 质押ERC20代币获取MetaNode奖励
     * 【前置条件】用户需要先approve合约，允许合约转移其代币
     *
     * @param _pid       Id of the pool to be deposited to 要质押到的资金池ID
     * @param _amount    Amount of staking tokens to be deposited 要质押的代币数量
     */
    function deposit(
        uint256 _pid,  // 资金池ID
        uint256 _amount  // 质押数量
    ) public whenNotPaused checkPid(_pid) {  // 合约未暂停 + 池ID有效
        require(_pid != 0, "deposit not support ETH staking");  // 校验：此函数不支持ETH质押（使用depositETH）
        Pool storage pool_ = pool[_pid];  // 获取资金池信息
        require(
            _amount > pool_.minDepositAmount,
            "deposit amount is too small"
        );  // 校验：质押数量必须大于最小质押数量（注意：这里是>而不是>=）

        if (_amount > 0) {  // 如果数量大于0
            IERC20(pool_.stTokenAddress).safeTransferFrom(  // 使用SafeERC20安全转账
                msg.sender,  // 从用户地址
                address(this),  // 到合约地址
                _amount  // 转账数量
            );  // 【技术重点】safeTransferFrom会处理非标准ERC20代币的回退
        }

        _deposit(_pid, _amount);  // 调用内部质押函数
    }

    /**
     * 解质押代币（发起解质押请求，需要等待锁定期后才能提取）
     * 【技术重点】解质押不会立即提取，而是创建请求，需要等待锁定期
     *
     * @param _pid       Id of the pool to be withdrawn from 要解质押的资金池ID
     * @param _amount    amount of staking tokens to be withdrawn 要解质押的代币数量
     */
    function unstake(
        uint256 _pid,  // 资金池ID
        uint256 _amount  // 解质押数量
    ) public whenNotPaused checkPid(_pid) whenNotWithdrawPaused {  // 合约未暂停 + 池ID有效 + 提现未暂停
        Pool storage pool_ = pool[_pid];  // 获取资金池信息
        User storage user_ = user[_pid][msg.sender];  // 获取用户信息

        require(user_.stAmount >= _amount, "Not enough staking token balance");  // 校验：用户质押数量必须足够

        updatePool(_pid);  // 更新池子奖励状态

        // 计算用户当前应得但未领取的MetaNode奖励
        uint256 pendingMetaNode_ = (user_.stAmount * pool_.accMetaNodePerST) /
            (1 ether) -  // 用户应得的总MetaNode
            user_.finishedMetaNode;  // 减去已完成的MetaNode

        if (pendingMetaNode_ > 0) {  // 如果有待分配的奖励
            user_.pendingMetaNode = user_.pendingMetaNode + pendingMetaNode_;  // 累加到待领取数量中
        }

        if (_amount > 0) {  // 如果解质押数量大于0
            user_.stAmount = user_.stAmount - _amount;  // 减少用户质押数量
            user_.requests.push(  // 添加解质押请求到队列
                UnstakeRequest({
                    amount: _amount,  // 解质押数量
                    unlockBlocks: block.number + pool_.unstakeLockedBlocks  // 解锁区块 = 当前区块 + 锁定区块数
                })
            );  // 【技术重点】使用数组存储多个解质押请求，支持分批解质押
        }

        pool_.stTokenAmount = pool_.stTokenAmount - _amount;  // 减少池子总质押数量
        // 更新用户已完成MetaNode数量（基于新的质押数量）
        user_.finishedMetaNode =
            (user_.stAmount * pool_.accMetaNodePerST) /
            (1 ether);  // 重新计算已完成数量

        emit RequestUnstake(msg.sender, _pid, _amount);  // 触发解质押请求事件
    }

    /**
     * 提取已解锁的解质押代币
     * 【技术重点】从队列头部移除已解锁的请求，支持ETH和ERC20代币
     *
     * @param _pid       Id of the pool to be withdrawn from 要提取的资金池ID
     */
    function withdraw(
        uint256 _pid  // 资金池ID
    ) public whenNotPaused checkPid(_pid) whenNotWithdrawPaused {  // 合约未暂停 + 池ID有效 + 提现未暂停
        Pool storage pool_ = pool[_pid];  // 获取资金池信息
        User storage user_ = user[_pid][msg.sender];  // 获取用户信息

        uint256 pendingWithdraw_;  // 可提取的总数量
        uint256 popNum_;  // 需要移除的请求数量
        // 遍历解质押请求列表，找到所有已解锁的请求
        for (uint256 i = 0; i < user_.requests.length; i++) {  // 从前往后遍历
            if (user_.requests[i].unlockBlocks > block.number) {  // 如果请求未解锁
                break;  // 由于请求按时间顺序排列，后续请求都未解锁，直接退出
            }
            pendingWithdraw_ = pendingWithdraw_ + user_.requests[i].amount;  // 累加可提取数量
            popNum_++;  // 增加移除计数
        }

        // 【技术重点】数组元素前移：将未解锁的请求前移，覆盖已解锁的请求
        for (uint256 i = 0; i < user_.requests.length - popNum_; i++) {  // 遍历需要保留的元素
            user_.requests[i] = user_.requests[i + popNum_];  // 将后面的元素前移
        }

        // 移除数组尾部的已处理元素
        for (uint256 i = 0; i < popNum_; i++) {  // 循环移除
            user_.requests.pop();  // 从数组尾部移除元素
        }

        if (pendingWithdraw_ > 0) {  // 如果有可提取的数量
            if (pool_.stTokenAddress == address(0x0)) {  // 如果是ETH池
                _safeETHTransfer(msg.sender, pendingWithdraw_);  // 安全转账ETH
            } else {  // 如果是ERC20代币池
                IERC20(pool_.stTokenAddress).safeTransfer(  // 安全转账ERC20代币
                    msg.sender,  // 转账给用户
                    pendingWithdraw_  // 转账数量
                );
            }
        }

        emit Withdraw(msg.sender, _pid, pendingWithdraw_, block.number);  // 触发提取事件
    }

    /**
     * 领取MetaNode奖励代币
     * 【技术重点】领取后清零pendingMetaNode，更新finishedMetaNode
     *
     * @param _pid       Id of the pool to be claimed from 要领取奖励的资金池ID
     */
    function claim(
        uint256 _pid  // 资金池ID
    ) public whenNotPaused checkPid(_pid) whenNotClaimPaused {  // 合约未暂停 + 池ID有效 + 领取未暂停
        Pool storage pool_ = pool[_pid];  // 获取资金池信息
        User storage user_ = user[_pid][msg.sender];  // 获取用户信息

        updatePool(_pid);  // 更新池子奖励状态

        // 计算用户待领取的MetaNode总数
        uint256 pendingMetaNode_ = (user_.stAmount * pool_.accMetaNodePerST) /
            (1 ether) -  // 当前应得的总MetaNode
            user_.finishedMetaNode +  // 减去已完成的MetaNode
            user_.pendingMetaNode;  // 加上待领取的MetaNode（unstake时累积的）

        if (pendingMetaNode_ > 0) {  // 如果有待领取的奖励
            user_.pendingMetaNode = 0;  // 清零待领取数量
            _safeMetaNodeTransfer(msg.sender, pendingMetaNode_);  // 安全转账MetaNode给用户
        }

        // 更新用户已完成MetaNode数量（基于当前质押数量）
        user_.finishedMetaNode =
            (user_.stAmount * pool_.accMetaNodePerST) /
            (1 ether);  // 重新计算已完成数量

        emit Claim(msg.sender, _pid, pendingMetaNode_);  // 触发领取事件
    }

    // ************************************** INTERNAL FUNCTION **************************************
    // 内部函数：只能被合约内部调用，不对外暴露
    /**
     * 内部质押函数，处理质押逻辑和奖励计算
     * 【技术重点】质押时先结算待分配奖励，再更新质押数量，最后更新已完成奖励
     *
     * @param _pid       Id of the pool to be deposited to 要质押到的资金池ID
     * @param _amount    Amount of staking tokens to be deposited 要质押的代币数量
     */
    function _deposit(uint256 _pid, uint256 _amount) internal {  // internal函数，只能内部调用
        Pool storage pool_ = pool[_pid];  // 获取资金池信息
        User storage user_ = user[_pid][msg.sender];  // 获取用户信息

        updatePool(_pid);  // 更新池子奖励状态

        // 如果用户已有质押，先结算待分配的奖励
        if (user_.stAmount > 0) {  // 如果用户之前有质押
            // uint256 accST = user_.stAmount.mulDiv(pool_.accMetaNodePerST, 1 ether);
            // 计算用户应得的总MetaNode（使用tryMul防止溢出）
            (bool success1, uint256 accST) = user_.stAmount.tryMul(pool_.accMetaNodePerST);   // 质押数量 * 累计每单位奖励
            require(success1, "user stAmount mul accMetaNodePerST overflow");  // 检查溢出
            (success1, accST) = accST.tryDiv(1 ether);  // 除以1e18，得到实际MetaNode数量
            require(success1, "accST div 1 ether overflow");  // 检查溢出

            // 计算待分配的MetaNode = 应得总数 - 已完成数量
            (bool success2, uint256 pendingMetaNode_) = accST.trySub(user_.finishedMetaNode);  // 减去已完成的MetaNode
            require(success2, "accST sub finishedMetaNode overflow");  // 检查溢出

            if (pendingMetaNode_ > 0) {  // 如果有待分配的奖励
                // 累加到待领取数量中（不立即转账，用户需要调用claim领取）
                (bool success3, uint256 _pendingMetaNode) = user_
                    .pendingMetaNode
                    .tryAdd(pendingMetaNode_);  // 累加待领取数量
                require(success3, "user pendingMetaNode overflow");  // 检查溢出
                user_.pendingMetaNode = _pendingMetaNode;  // 更新待领取数量
            }
        }

        // 更新用户质押数量
        if (_amount > 0) {  // 如果质押数量大于0
            (bool success4, uint256 stAmount) = user_.stAmount.tryAdd(_amount);  // 累加质押数量
            require(success4, "user stAmount overflow");  // 检查溢出
            user_.stAmount = stAmount;  // 更新用户质押数量
        }

        // 更新池子总质押数量
        (bool success5, uint256 stTokenAmount) = pool_.stTokenAmount.tryAdd(
            _amount  // 累加池子总质押数量
        );
        require(success5, "pool stTokenAmount overflow");  // 检查溢出
        pool_.stTokenAmount = stTokenAmount;  // 更新池子总质押数量

        // user_.finishedMetaNode = user_.stAmount.mulDiv(pool_.accMetaNodePerST, 1 ether);
        // 更新用户已完成MetaNode数量（基于新的质押数量）
        (bool success6, uint256 finishedMetaNode) = user_.stAmount.tryMul(
            pool_.accMetaNodePerST  // 新质押数量 * 累计每单位奖励
        );
        require(success6, "user stAmount mul accMetaNodePerST overflow");  // 检查溢出

        (success6, finishedMetaNode) = finishedMetaNode.tryDiv(1 ether);  // 除以1e18
        require(success6, "finishedMetaNode div 1 ether overflow");  // 检查溢出

        user_.finishedMetaNode = finishedMetaNode;  // 更新已完成MetaNode数量

        emit Deposit(msg.sender, _pid, _amount);  // 触发质押事件
    }

    /**
     * 安全的MetaNode转账函数，防止因舍入误差导致合约余额不足
     * 【技术重点】如果合约余额不足，只转账实际余额，避免转账失败
     */
    function _safeMetaNodeTransfer(address _to, uint256 _amount) internal {
        uint256 MetaNodeBal = MetaNode.balanceOf(address(this));  // 获取合约中MetaNode余额

        if (_amount > MetaNodeBal) {  // 如果要转账的数量大于余额
            MetaNode.transfer(_to, MetaNodeBal);  // 只转账实际余额
        } else {  // 如果余额足够
            MetaNode.transfer(_to, _amount);  // 转账指定数量
        }
    }

    /**
     * 安全的ETH转账函数，处理ETH转账的回退机制
     * 【技术重点】使用call进行ETH转账，检查返回值，处理可能失败的情况
     *
     * @param _to        Address to get transferred ETH 接收ETH的地址
     * @param _amount    Amount of ETH to be transferred 要转账的ETH数量
     */
    function _safeETHTransfer(address _to, uint256 _amount) internal {
        // 使用call进行ETH转账，返回成功标志和数据
        (bool success, bytes memory data) = address(_to).call{value: _amount}(
            ""  // 空数据，只转账ETH
        );

        require(success, "ETH transfer call failed");  // 检查call是否成功
        if (data.length > 0) {  // 如果有返回数据
            require(
                abi.decode(data, (bool)),  // 解码返回数据为bool类型
                "ETH transfer operation did not succeed"  // 检查操作是否成功
            );  // 【技术重点】某些合约的receive/fallback函数可能返回bool值
        }
    }


    /**
     * 【技术重点：UUPS升级授权】只有UPGRADE_ROLE角色可以授权合约升级
     */
    function _authorizeUpgrade(
        address newImplementation  // 新的实现合约地址
    ) internal override onlyRole(UPGRADE_ROLE) {}  // 内部函数，只有升级角色可调用
}
