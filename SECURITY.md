# Security policy

ArchLiquid is currently a testnet preview and has not been audited by an external
security firm.

The implementation is Compound-v2-derived but materially changes its interest
clock, rate model, market activation, oracle/liquidation policy, supply caps,
and flash-loan surface. Upstream Compound reviews do not cover these changes or
their deployment configuration.

Public callers cannot replace the comptroller or market configuration. The
Unitroller and cToken administrators can, however, upgrade the comptroller,
replace a cToken's comptroller or interest model, change supported risk
parameters, and reduce reserves. Treat those administrators as fully trusted;
mainnet use requires a reviewed multisig, timelock, monitoring, and an
independent audit.

Please report suspected vulnerabilities privately through GitHub’s private
vulnerability reporting flow when available. If that flow is unavailable,
contact `hello@archliquid.com` and avoid opening a public issue with exploit
details. Do not test against systems, wallets, or funds you do not own.
