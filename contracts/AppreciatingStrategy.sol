//SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {

    function totalSupply() external view returns (uint256);
    
    function symbol() external view returns(string memory);
    
    function name() external view returns(string memory);

    /**
     * @dev Returns the amount of tokens owned by `account`.
     */
    function balanceOf(address account) external view returns (uint256);
    
    /**
     * @dev Returns the number of decimal places
     */
    function decimals() external view returns (uint8);

    /**
     * @dev Moves `amount` tokens from the caller's account to `recipient`.
     *
     * Returns a boolean value indicating whether the operation succeeded.
     *
     * Emits a {Transfer} event.
     */
    function transfer(address recipient, uint256 amount) external returns (bool);

    /**
     * @dev Returns the remaining number of tokens that `spender` will be
     * allowed to spend on behalf of `owner` through {transferFrom}. This is
     * zero by default.
     *
     * This value changes when {approve} or {transferFrom} are called.
     */
    function allowance(address owner, address spender) external view returns (uint256);

    /**
     * @dev Sets `amount` as the allowance of `spender` over the caller's tokens.
     *
     * Returns a boolean value indicating whether the operation succeeded.
     *
     * IMPORTANT: Beware that changing an allowance with this method brings the risk
     * that someone may use both the old and the new allowance by unfortunate
     * transaction ordering. One possible solution to mitigate this race
     * condition is to first reduce the spender's allowance to 0 and set the
     * desired value afterwards:
     * https://github.com/ethereum/EIPs/issues/20#issuecomment-263524729
     *
     * Emits an {Approval} event.
     */
    function approve(address spender, uint256 amount) external returns (bool);

    /**
     * @dev Moves `amount` tokens from `sender` to `recipient` using the
     * allowance mechanism. `amount` is then deducted from the caller's
     * allowance.
     *
     * Returns a boolean value indicating whether the operation succeeded.
     *
     * Emits a {Transfer} event.
     */
    function transferFrom(address sender, address recipient, uint256 amount) external returns (bool);

    /**
     * @dev Emitted when `value` tokens are moved from one account (`from`) to
     * another (`to`).
     *
     * Note that `value` may be zero.
     */
    event Transfer(address indexed from, address indexed to, uint256 value);

    /**
     * @dev Emitted when the allowance of a `spender` for an `owner` is set by
     * a call to {approve}. `value` is the new allowance.
     */
    event Approval(address indexed owner, address indexed spender, uint256 value);
}

abstract contract ReentrancyGuard {
    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED = 2;

    uint256 private _status;

    constructor() {
        _status = _NOT_ENTERED;
    }

    /**
     * @dev Prevents a contract from calling itself, directly or indirectly.
     */
    modifier nonReentrant() {
        // On the first call to nonReentrant, _notEntered will be true
        require(_status != _ENTERED, "ReentrancyGuard: reentrant call");

        // Any calls to nonReentrant after this point will fail
        _status = _ENTERED;

        _;

        // By storing the original value once again, a refund is triggered (see
        // https://eips.ethereum.org/EIPS/eip-2200)
        _status = _NOT_ENTERED;
    }
}

interface IBeefyVault {
    function want() external view returns (IERC20);
    function getPricePerFullShare() external view returns (uint256);
    function depositAll() external;
    function deposit(uint _amount) external;
    function withdrawAll() external;
    function withdraw(uint256 _shares) external;
    function balanceOf(address _owner) external view returns (uint256);
    function totalSupply() external view returns (uint256);
}

interface IVault {
    function setReferralInfo(address depositor, address referrer) external;
    function referredBy(address depositor) external view returns (address);
}

contract StablrStrategy is ReentrancyGuard {

    address public vault;
    address public owner;
    address public immutable want;       // 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913 - USDC
    address public immutable strategy;   // 0xf779fBa773b28472749c071C5185e99014850406 - Beefy USDC Vault

    string public name;
    string public symbol;
    uint8 public constant decimals = 18;

    mapping ( address => uint256 ) public userShares;
    mapping ( address => uint256 ) public userDepositsWANT;
    mapping ( address => uint256 ) public userWithdrawalsWANT;
    uint256 public totalShares;

    bool public isDeprecated;

    // Fees
    uint256 public mintFee     = 99750;  // 0.25% mint fee
    uint256 public sellFee     = 99750;  // 0.25% redeem fee
    uint256 private constant feeDenominator = 10 ** 5;

    // Percent of fee going to vault
    uint256 public feePercentageForFeeTo = 50;

    // Percentage of fee going to referrer (if any)
    uint256 public referrerFeePercentage = 50;

    // Precision
    uint256 public constant precision = 10 ** 18;

    // maps a user to the one who referred them
    mapping ( address => address ) public referredBy;

    event Deposit(address indexed user, uint256 amount, uint256 shares);
    event Withdrawal(address indexed user, uint256 shares, uint256 assetsWithdrawn);
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Deprecated(bool isDeprecated);
    event VaultSet(address indexed vault);
    event ReferralFeeTaken(address indexed ref, address indexed depositor, uint256 fees);
    event OwnerSet(address indexed owner);

    modifier onlyOwner() {
        require(msg.sender == owner, "Only vault can call this function");
        _;
    }

    constructor(address _strategy, address _vault) {
        owner = msg.sender;
        vault = _vault;
        strategy = _strategy;
        want = address(IBeefyVault(_strategy).want());
        name = string.concat("Stablr ", IERC20(want).name());
        symbol = string.concat("stablr-", IERC20(want).symbol());
    }

    function setVault(address _vault) external onlyOwner {
        vault = _vault;
        emit VaultSet(_vault);
    }

    function setOwner(address _owner) external onlyOwner {
        owner = _owner;
        emit OwnerSet(_owner);
    }

    /**
     * @notice Withdraw all assets from the vault and credit the holders
     * @dev Only the vault can call this function. Useful for when strategies are being replaced or migrated.
     */
    function withdrawAllAndCreditHolders() external onlyOwner {
        IBeefyVault(strategy).withdrawAll();
        isDeprecated = true;
        emit Deprecated(true);
    }

    function setFeePercentageForFeeTo(uint256 _feePercentageForFeeTo) external onlyOwner {
        require(_feePercentageForFeeTo <= 75, "Fee percentage for fee to must be less than or equal to 75");
        feePercentageForFeeTo = _feePercentageForFeeTo;
    }

    function setReferrerFeePercentage(uint256 _referrerFeePercentage) external onlyOwner {
        require(_referrerFeePercentage <= 100, "Referrer fee percentage must be less than or equal to 100");
        referrerFeePercentage = _referrerFeePercentage;
    }

    function setMintFee(uint256 _mintFee) external onlyOwner {
        require(_mintFee >= 99000 && _mintFee <= feeDenominator, "Mint fee must be less than or equal to 1%");
        mintFee = _mintFee;
    }

    function setSellFee(uint256 _sellFee) external onlyOwner {
        require(_sellFee >= 99000 && _sellFee <= feeDenominator, "Sell fee must be less than or equal to 1%");
        sellFee = _sellFee;
    }
    
    function balanceOf(address _owner) public view returns (uint256) {
        return userShares[_owner];
    }

    function balanceOfWant(address _owner) public view returns (uint256) {
        return IERC20(want).balanceOf(_owner);
    }

    function balanceOfWantInStrategy(address _owner) public view returns (uint256) {
        return valueOfBeefyShares(amountOut(userShares[_owner]));
    }

    function totalSupply() public view returns (uint256) {
        return totalShares;
    }

    function totalBeefyShares() external view returns (uint256) {
        return amountOut(totalShares);
    }

    function totalSupplyInStrategy() external view returns (uint256) {
        return valueOfBeefyShares(amountOut(totalShares));
    }

    function claimAssets() external nonReentrant {
        require(isDeprecated, "Strategy is not deprecated");
        _claimAssets(msg.sender);
    }

    function claimAssetsBatch(address[] calldata users) external nonReentrant {
        require(isDeprecated, "Strategy is not deprecated");
        for (uint256 i = 0; i < users.length; i++) {
            _claimAssets(users[i]);
        }
    }

    function _claimAssets(address user) internal {
        // allow holders to redeem their shares -> also allow for publicly callable function since it only credits holders!
        uint256 shares = userShares[user];
        require(shares > 0, "No shares to claim");

        uint256 totalAssets = IERC20(want).balanceOf(address(this));
        require(totalAssets > 0, "No assets to claim");

        uint256 shareOfAssets = ( shares * totalAssets ) / totalShares;
        require(shareOfAssets > 0, "Share of assets is 0");

        // deduct the shares from the user
        userShares[user] = 0;
        totalShares -= shares;

        // transfer the assets to the user
        require(IERC20(want).transfer(user, shareOfAssets), "Transfer failed");
        emit Withdrawal(user, shares, shareOfAssets);
        emit Transfer(user, address(0), shares);
    }

    function deposit(address user, uint256 _amount, address ref) external nonReentrant {
        require(!isDeprecated, "Strategy is deprecated");
        require(_amount > 0, "Invalid amount");
        require(user != address(0), "Invalid user");

        // ensure balance and allowance
        require(IERC20(want).balanceOf(msg.sender) >= _amount, "Insufficient balance");
        require(IERC20(want).allowance(msg.sender, address(this)) >= _amount, "Insufficient allowance");

        // track amount received
        uint256 balanceWantBefore = IERC20(want).balanceOf(address(this));
        require(IERC20(want).transferFrom(msg.sender, address(this), _amount), "Transfer failed");
        uint256 balanceWantAfter = IERC20(want).balanceOf(address(this));
        require(balanceWantAfter > balanceWantBefore, "Transfer failed");
        uint256 amountReceived = balanceWantAfter - balanceWantBefore;

        // track amount deposited into vault
        uint256 balanceBefore = IBeefyVault(strategy).balanceOf(address(this));
        IERC20(want).approve(strategy, amountReceived);
        IBeefyVault(strategy).deposit(amountReceived);
        uint256 balanceAfter = IBeefyVault(strategy).balanceOf(address(this));
        require(balanceAfter > balanceBefore, "Deposit failed");

        // determine how many shares were minted
        uint256 strategySharesMinted = balanceAfter - balanceBefore;
        require(strategySharesMinted > 0, "Deposit too small");

        // if this is the first purchase, use new amount
        uint256 relevantBacking = balanceBefore == 0
            ? balanceAfter
            : balanceBefore;

        // Handle Minting
        _mintTo(user, strategySharesMinted, relevantBacking, amountReceived, ref);
    }

    /** Handles Minting Logic To Create New Stablr Shares */
    function _mintTo(
        address recipient,
        uint256 received,
        uint256 totalBacking,
        uint256 wantAmount,
        address ref
    ) internal returns (uint256) {

        // tokens to mint
        uint256 nTokensToMint = tokensToMint(received, totalBacking);

        // tokens to mint with no tax
        uint256 nTokensToMintNoTax = ( totalShares * received ) / totalBacking;

        // whether fee was applied or not
        bool hasFee = totalShares > 0;

        // ensure there are tokens to mint
        require(nTokensToMint > 0, "Zero Amount To Mint");

        // credit the user with their shares
        unchecked {
            userShares[recipient] += nTokensToMint;
            totalShares += nTokensToMint;
            userDepositsWANT[recipient] += wantAmount;
        }
        emit Deposit(recipient, wantAmount, nTokensToMint);
        emit Transfer(address(0), recipient, nTokensToMint);

        // apply fee to tax taken
        if (hasFee && nTokensToMintNoTax > nTokensToMint) {
            _takeFee(nTokensToMintNoTax - nTokensToMint, ref);
        }

        return nTokensToMint;
    }

    function withdraw(uint256 _shares, address to) external nonReentrant returns (uint256 assetsWithdrawn) {
        require(userShares[msg.sender] >= _shares, "Insufficient shares");
        require(_shares > 0, "Invalid shares");
        require(!isDeprecated, "Strategy is deprecated");

        // tokens post fee to swap for underlying asset
        uint256 sharesToWithdraw = ( _shares * sellFee ) / feeDenominator;

        // value of taxed tokens
        uint256 amountBeefySharesToWithdraw = amountOut(sharesToWithdraw);
        require(amountBeefySharesToWithdraw > 0, "Withdraw too small");

        // Take Fee
        uint fee = _shares - sharesToWithdraw;
        _takeFee(fee, address(0));

        // deduct the shares from the user
        unchecked {
            userShares[msg.sender] -= _shares;
            totalShares -= _shares;
        }

        // want balance before withdrawal
        uint256 wantBalanceBefore = IERC20(want).balanceOf(address(this));

        // withdraw the assets from the strategy
        IBeefyVault(strategy).withdraw(amountBeefySharesToWithdraw);

        // want balance after withdrawal
        uint256 wantBalanceAfter = IERC20(want).balanceOf(address(this));
        require(wantBalanceAfter > wantBalanceBefore, "Withdrawal failed");

        // determine how many assets were withdrawn
        assetsWithdrawn = wantBalanceAfter - wantBalanceBefore;

        unchecked {
            userWithdrawalsWANT[msg.sender] += assetsWithdrawn;
        }

        // transfer the assets to the user OR swap for USDC
        require(IERC20(want).transfer(to, assetsWithdrawn), "Transfer failed");
        emit Withdrawal(msg.sender, _shares, assetsWithdrawn);
        emit Transfer(msg.sender, address(0), _shares);
    }

    function valueOfBeefyShares(uint256 _shares) public view returns (uint256) {
        return _shares * getPricePerFullShare() / 1e18;
    }

    function getPricePerFullShare() public view returns (uint256) {
        return IBeefyVault(strategy).getPricePerFullShare();
    }

    function shareBalanceInStrategy() external view returns (uint256) {
        return IBeefyVault(strategy).balanceOf(address(this));
    }

    function getStrategyTVL() external view returns (uint256) {
        return IBeefyVault(strategy).totalSupply() * getPricePerFullShare() / 1e18;
    }

    function getStrategyTotalSupply() external view returns (uint256) {
        return IBeefyVault(strategy).totalSupply();
    }

    function wantBalanceInStrategy() external view returns (uint256) {
        return valueOfBeefyShares(IBeefyVault(strategy).balanceOf(address(this)));
    }

    /** Takes Fee */
    function _takeFee(uint mFee, address ref) internal {
        // send percentage to fee recipient
        uint256 fee = ( mFee * feePercentageForFeeTo ) / 100;

        // split fee for protocol and ref
        uint256 protocolFee;
        uint256 refFee;
        address savedRef = IVault(vault).referredBy(msg.sender);

        if (savedRef == address(0)) {
            if (ref != address(0) && ref != msg.sender) {
                // set ref info
                IVault(vault).setReferralInfo(msg.sender, ref);

                // update saved ref
                savedRef = ref;

                // determine ref fee
                refFee = ( fee * referrerFeePercentage ) / 100;
                protocolFee = fee - refFee;
            } else {
                protocolFee = fee;
                refFee = 0;
            }
        } else {
            // user already has a ref, credit him
            refFee = ( fee * referrerFeePercentage ) / 100;
            protocolFee = fee - refFee;
        }

        if (refFee > 0 && savedRef != address(0)) {
            unchecked {
                userShares[savedRef] += refFee;
                totalShares += refFee;
            }
            emit Transfer(address(0), savedRef, refFee);
            emit ReferralFeeTaken(savedRef, msg.sender, refFee);
        }
        
        if (protocolFee > 0) {
            unchecked {
                userShares[owner] += protocolFee;
                totalShares += protocolFee;
            }
            emit Transfer(address(0), owner, protocolFee);
        }
    }

    function tokensToMint(
        uint256 received,
        uint256 totalBacking
    ) public view returns (uint256) {
        if (totalShares == 0 || totalBacking == 0) {
            return received;
        }
        uint256 noTaxShares = (totalShares * received) / totalBacking;
        uint256 d = 100 - feePercentageForFeeTo;
        uint256 c = totalShares + (noTaxShares * feePercentageForFeeTo) / 100;
        uint256 rf = (received * mintFee) / feeDenominator;
        uint256 denomPart = (received * mintFee * d) / (feeDenominator * 100);
        uint256 denom = totalBacking + received - denomPart;
        return (rf * c) / denom;
    }
    
    /**
        Amount Of Underlying To Receive For `numTokens` of Vault Shares
     */
    function amountOut(uint256 numTokens) public view returns (uint256) {
        return ( _calculatePrice() * numTokens ) / precision;
    }

    function amountOutInWant(uint256 numTokens) public view returns (uint256) {
        return valueOfBeefyShares(amountOut(numTokens));
    }

    /** Returns the value of `holder`'s holdings */
    function getValueOfHoldings(address holder) public view returns (uint256) {
        return amountOut(userShares[holder]);
    }

    /** Price Of Vault Shares in Underlying Beefy Shares With 18 Points Of Precision */
    function calculatePrice() external view returns (uint256) {
        return _calculatePrice();
    }

    /** Returns the Current Price of 1 Token */
    function _calculatePrice() internal view returns (uint256) {
        if (totalShares == 0) {
            return precision;
        }
        uint256 backingValue = IBeefyVault(strategy).balanceOf(address(this));
        return ( ( backingValue * precision ) / totalShares );
    }

}