// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IkiminaChain - IkiminaGroup
/// @notice Records contributions, loans and repayments of one ikimina (savings group).
///         A loan is paid out only after 2 of the 3 officers approve it.
contract IkiminaGroupTest {
    // ---------------------------------------------------------------- types
    enum LoanStatus { None, Requested, Disbursed, Repaid, Rejected }

    struct Member {
        bool active;
        uint256 totalContributed; // all savings paid in (wei)
        bool hasOpenLoan;
    }

    struct Loan {
    address borrower;
    uint256 amount;          // Principal in wei
    uint256 interest;        // Total interest in wei
    uint256 totalRepayment;  // Principal + interest
    uint256 repaid;          // Amount repaid so far
    uint8 approvals;
    LoanStatus status;
    uint64 requestedAt;
    uint64 dueDate;
}
    // ---------------------------------------------------------------- state
    uint8 public constant APPROVALS_NEEDED = 2;
    uint256 public constant LOAN_MULTIPLIER = 3; // max loan = 3 x own savings

    // Loan interest and repayment rules
    uint256 public constant MONTHLY_INTEREST_RATE = 5;
    uint256 public constant LOAN_DURATION_MONTHS = 3;
    uint256 public constant LOAN_DURATION_DAYS = 0;

    // Late repayment penalty in Rwandan francs
    uint256 public constant LATE_PENALTY_RWF = 500;

   // Ikimina savings rules in Rwandan francs
    uint256 public constant SHARE_PRICE_RWF = 1000;
    uint256 public constant MAX_SHARES = 5;
    uint256 public constant SOCIAL_FUND_RWF = 200;
    
    uint256 public immutable minContribution;
    address[3] public officers;
    mapping(address => bool) public isOfficer;

    mapping(address => Member) public members;
    mapping(address => uint256) public savingsRWF;
    mapping(address => uint256) public socialFundRWF;
    mapping(uint256 => bool) public penaltyApplied;
    mapping(uint256 => uint256) public loanPenaltyRWF;

    address[] private memberList;

    Loan[] private loans;
    mapping(uint256 => mapping(address => bool)) public hasApproved;

    bool private locked; // reentrancy guard

    // ---------------------------------------------------------------- events
    event MemberAdded(address indexed member, address indexed addedBy);
    event SharesRecorded(
    address indexed member,
    uint256 shares,
    uint256 savingsAmountRWF,
    uint256 socialAmountRWF
);
    event Contributed(address indexed member, uint256 amount, uint256 newTotal);
    event LoanRequested(uint256 indexed loanId, address indexed borrower, uint256 amount);
    event LoanApproved(uint256 indexed loanId, address indexed officer, uint8 approvals);
    event LoanDisbursed(uint256 indexed loanId, address indexed borrower, uint256 amount);
    event LoanRejected(uint256 indexed loanId, address indexed officer);
    event LoanRepaid(uint256 indexed loanId, address indexed borrower, uint256 amount, uint256 remaining);
    event LatePenaltyApplied(
    uint256 indexed loanId,
    address indexed borrower,
    uint256 amountRWF
);

    // ---------------------------------------------------------------- errors
    error NotOfficer();
    error NotMember();
    error AlreadyMember();
    error InvalidAddress();
    error DuplicateOfficer();
    error BelowMinimum(uint256 sent, uint256 minimum);
    error LoanTooLarge(uint256 requested, uint256 allowed);
    error InsufficientGroupFunds(uint256 requested, uint256 available);
    error OpenLoanExists();
    error UnknownLoan();
    error WrongStatus(LoanStatus current);
    error AlreadyApproved();
    error CannotApproveOwnLoan();
    error NotBorrower();
    error Overpayment(uint256 sent, uint256 remaining);
    error TransferFailed();
    error Reentrancy();

    // ---------------------------------------------------------------- modifiers
    modifier onlyOfficer() {
        if (!isOfficer[msg.sender]) revert NotOfficer();
        _;
    }

    modifier onlyMember() {
        if (!members[msg.sender].active) revert NotMember();
        _;
    }

    modifier nonReentrant() {
        if (locked) revert Reentrancy();
        locked = true;
        _;
        locked = false;
    }

    // ---------------------------------------------------------------- constructor
    /// @param _officers president, treasurer and secretary (they become members too)
    /// @param _minContribution smallest contribution accepted, in wei
    constructor(address[3] memory _officers, uint256 _minContribution) {
        for (uint256 i = 0; i < 3; i++) {
            address o = _officers[i];
            if (o == address(0)) revert InvalidAddress();
            if (isOfficer[o]) revert DuplicateOfficer();
            isOfficer[o] = true;
            officers[i] = o;
            members[o].active = true;
            memberList.push(o);
            emit MemberAdded(o, msg.sender);
        }
        minContribution = _minContribution;
    }

    // ---------------------------------------------------------------- members
    function addMember(address member) external onlyOfficer {
        if (member == address(0)) revert InvalidAddress();
        if (members[member].active) revert AlreadyMember();
        members[member].active = true;
        memberList.push(member);
        emit MemberAdded(member, msg.sender);
    }

    /// @notice Pay a contribution into the group fund.
    function contribute() external payable onlyMember {
        if (msg.value < minContribution) revert BelowMinimum(msg.value, minContribution);
        Member storage m = members[msg.sender];
        m.totalContributed += msg.value;
        emit Contributed(msg.sender, msg.value, m.totalContributed);
    }

    // Record savings shares in Rwandan francs
function recordShares(
    address member,
    uint256 shares
) external onlyOfficer {
    require(members[member].active, "Member not registered");
    require(shares >= 1 && shares <= MAX_SHARES, "Shares must be 1-5");

    uint256 savingsAmount = shares * SHARE_PRICE_RWF;

    savingsRWF[member] += savingsAmount;
    socialFundRWF[member] += SOCIAL_FUND_RWF;

    emit SharesRecorded(
        member,
        shares,
        savingsAmount,
        SOCIAL_FUND_RWF
    );
}

    // ---------------------------------------------------------------- loans
    function requestLoan(uint256 amount) external onlyMember returns (uint256 loanId) {
        Member storage m = members[msg.sender];
        if (m.hasOpenLoan) revert OpenLoanExists();
        uint256 allowed = m.totalContributed * LOAN_MULTIPLIER;
        if (amount == 0 || amount > allowed) revert LoanTooLarge(amount, allowed);
        if (amount > address(this).balance) revert InsufficientGroupFunds(amount, address(this).balance);

        m.hasOpenLoan = true;
        loanId = loans.length;
        uint256 interest = (amount * MONTHLY_INTEREST_RATE * LOAN_DURATION_MONTHS) / 100;

    loans.push(Loan({
    borrower: msg.sender,
    amount: amount,
    interest: interest,
    totalRepayment: amount + interest,
    repaid: 0,
    approvals: 0,
    status: LoanStatus.Requested,
    requestedAt: uint64(block.timestamp),
    dueDate: uint64(block.timestamp + LOAN_DURATION_DAYS * 1 days)
}));
        emit LoanRequested(loanId, msg.sender, amount);
    }

    /// @notice An officer approves a loan. The 2nd approval pays the loan out.
    function approveLoan(uint256 loanId) external onlyOfficer nonReentrant {
        Loan storage l = _loan(loanId);
        // checks
        if (l.status != LoanStatus.Requested) revert WrongStatus(l.status);
        if (l.borrower == msg.sender) revert CannotApproveOwnLoan();
        if (hasApproved[loanId][msg.sender]) revert AlreadyApproved();
        // effects
        hasApproved[loanId][msg.sender] = true;
        l.approvals += 1;
        emit LoanApproved(loanId, msg.sender, l.approvals);

        if (l.approvals >= APPROVALS_NEEDED) {
            if (l.amount > address(this).balance) revert InsufficientGroupFunds(l.amount, address(this).balance);
            l.status = LoanStatus.Disbursed;
            emit LoanDisbursed(loanId, l.borrower, l.amount);
            // interaction (last)
            (bool ok, ) = payable(l.borrower).call{value: l.amount}("");
            if (!ok) revert TransferFailed();
        }
    }

    function rejectLoan(uint256 loanId) external onlyOfficer {
        Loan storage l = _loan(loanId);
        if (l.status != LoanStatus.Requested) revert WrongStatus(l.status);
        l.status = LoanStatus.Rejected;
        members[l.borrower].hasOpenLoan = false;
        emit LoanRejected(loanId, msg.sender);
    }

    // Apply a late payment penalty once per overdue loan
function applyLatePenalty(uint256 loanId) external onlyOfficer {
    Loan storage l = _loan(loanId);

    require(
        l.status == LoanStatus.Disbursed,
        "Loan not active"
    );

    require(
        block.timestamp > l.dueDate,
        "Loan not overdue"
    );

    require(
        !penaltyApplied[loanId],
        "Penalty already applied"
    );

    penaltyApplied[loanId] = true;
    loanPenaltyRWF[loanId] = LATE_PENALTY_RWF;

    emit LatePenaltyApplied(
        loanId,
        l.borrower,
        LATE_PENALTY_RWF
    );
}

    /// @notice The borrower repays part or all of a loan.
    function repayLoan(uint256 loanId) external payable {
        Loan storage l = _loan(loanId);
        if (l.borrower != msg.sender) revert NotBorrower();
        if (l.status != LoanStatus.Disbursed) revert WrongStatus(l.status);
        uint256 remaining = l.totalRepayment - l.repaid;
        if (msg.value == 0 || msg.value > remaining) revert Overpayment(msg.value, remaining);

        l.repaid += msg.value;
        remaining -= msg.value;
        if (remaining == 0) {
            l.status = LoanStatus.Repaid;
            members[msg.sender].hasOpenLoan = false;
        }
        emit LoanRepaid(loanId, msg.sender, msg.value, remaining);
    }

    // ---------------------------------------------------------------- views (free, anyone)
    function getLoan(uint256 loanId) external view returns (Loan memory) {
        return _loan(loanId);
    }

    function loanCount() external view returns (uint256) {
        return loans.length;
    }

    function getMembers() external view returns (address[] memory) {
        return memberList;
    }

    function groupBalance() external view returns (uint256) {
        return address(this).balance;
    }

    function _loan(uint256 loanId) private view returns (Loan storage) {
        if (loanId >= loans.length) revert UnknownLoan();
        return loans[loanId];
    }
}
