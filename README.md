# KametiFi Sahayata — PoCC v2

Working-capital credit for Indian MSMEs (kirana stores, boutiques, medicals). Exact rupee pricing for the store owner, USDC tranche liquidity on Base L2, and an ML risk engine that sizes each loan from cash-flow data shared with consent.

The project has **three systems that are kept strictly separate**:

| Folder | What it is | Live |
|---|---|---|
| `01-contracts-and-backend/` | Solidity contracts (Hardhat), ML Risk Engine + B2B2C Gateway | API: https://kametifi-backend.embarko.app |
| `02-store-owner-app/` | Store Owner App (INR view + lender view) — single HTML file | https://kametifi-sahayata.embarko.app |
| `03-risk-analyst-terminal/` | Risk Analyst Terminal (waterfall, ML calibration, FX shield) — single HTML file | https://kametifi-analyst.embarko.app |

## Verified results

| Check | Result |
|---|---|
| `npx hardhat test` | 8 / 8 passing |
| `scripts/test_ml_pipeline.py` | 8 / 8 PASS (Brier 0.1531, ECE 0.0500, scoring under 5 ms) |
| `scripts/stress_sim.py` | 10,000 runs: senior $0-loss rate 100.00%, mean junior loss $9.44 |

## Contracts

`MockUSDC`, `PoCCVerifier`, `VerifierRouter`, `AARegistry`, `AAProofAdapter`, `CreditRegistry`, `ZKCreditCredential`, `Circle`, `TrancheVault` (Junior + Senior), `LoanManager`, `CashflowHook`, `TransitionGateway`.

The local Hardhat deployment addresses are in `01-contracts-and-backend/deployments/hardhat-local.json`.

## Run it locally

Requirements: Node 18+ and Python 3.10+.

```bash
cd 01-contracts-and-backend
cp .env.example .env              # fill in values; never commit .env
npm install
pip install -r requirements.txt
npx hardhat compile               # offline? use: USE_SOLCJS=1 npx hardhat compile
npx hardhat test
python3 scripts/test_ml_pipeline.py
python3 scripts/stress_sim.py
npx hardhat run scripts/deploy_base_sepolia.js --network hardhat
bash run_backend.sh               # ML engine :8099, gateway :8100
```

Health checks: `http://127.0.0.1:8099/health` and `http://127.0.0.1:8100/api/v1/health`.

Frontends (each one is a standalone static page):

```bash
cd 02-store-owner-app && python3 -m http.server 3001
cd 03-risk-analyst-terminal && python3 -m http.server 3002
```

## Deploy to Base Sepolia

1. In `.env`, set `DEPLOYER_PRIVATE_KEY` to a **testnet-only** wallet key and set `BASE_SEPOLIA_RPC`.
2. Fund that wallet from a Base Sepolia faucet.
3. Run `npx hardhat run scripts/deploy_base_sepolia.js --network baseSepolia`. The addresses are written to `deployments/base-sepolia.json`.

## Hosted backend API

Base URL: https://kametifi-backend.embarko.app (source: `01-contracts-and-backend/scripts/app.py`)

| Method | Path | Service |
|---|---|---|
| GET | `/health` | ML Risk Engine |
| POST | `/score` | ML Risk Engine |
| GET | `/api/v1/health` | B2B2C Gateway |
| POST | `/api/v1/merchant/eligibility` | B2B2C Gateway |
| POST | `/api/v1/merchant/disburse` | B2B2C Gateway |

## Auto-deploy from GitHub

`.github/workflows/deploy.yml` redeploys all three Embarko apps after CI passes on `main`. It needs one repository secret, `EMBARKO_DEPLOY_TOKEN` (your Embarko key). Each app folder's `embarko.json` holds its app id, so every deploy updates the same app.

## CI

GitHub Actions (`.github/workflows/ci.yml`) compiles the contracts and runs the Hardhat tests, the ML pipeline tests and the stress simulation on every push.

## License

MIT — see [LICENSE](LICENSE).
