# Aztec fees in the engine

The engine (`web/src/worker.ts`) pays every Aztec transaction through the network's fee payer, chosen in `web/src/fee.ts`:

- no `feeFpc` in the `init` arguments (the testnet): Aztec's SponsoredFPC, as before;
- `feeFpc` set (mainnet has no SponsoredFPC): our `CrispFpc` (crisp repo, `extensions/aztec/contracts/crisp_fpc`). The engine asks
  `feeTicketUrl` (the poll site's `POST /api/fee-ticket { account }`) for a single-use ticket whenever the wallet builds a payment and puts it in
  the transaction's fee call; the gas limits are fixed to the node's per-transaction maximum, which the FPC's policy admits.

The Dart host passes both in `engine.call('init', { nodeUrl, aztecContract, interfold, feeFpc, feeTicketUrl })`. `crisp-fpc.json` is the
FPC's contract artifact (`pnpm fpc-artifact <out>` in the crisp repo's `extensions/aztec/sdk`); the wallet needs it to run the ticket check
privately. The ticket service and its limits: crisp-signal's `FEES.md`.
