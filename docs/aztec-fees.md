# Aztec fees in the engine

The engine (`web/src/worker.ts`) pays every Aztec transaction through the network's fee payer, chosen in `web/src/fee.ts` from the `init`
arguments the Dart host sends (`AztecPollConfig`, `app/lib/src/aztec/aztec_config.dart`):

| Network | Fee payer | Host configuration |
| --- | --- | --- |
| Testnet | Aztec's SponsoredFPC, which pays for everything | none: the host passes no `feeFpc` |
| Mainnet | `CrispFpc`, our own fee payer (crisp repo, `extensions/aztec/contracts/crisp_fpc`) | `--dart-define=MAINNET_FEE_FPC=0x…` (**required**: a mainnet build without it throws at launch, naming it); `init` gets `feeFpc` and `feeTicketUrl` |

There is no SponsoredFPC fallback on mainnet (the network has none), and a testnet build never passes an FPC. `feeTicketUrl` is not a
define: it is derived from the server URL (`{serverUrl}/voting/remote-input/fee-ticket`, `AztecPollConfig.feeTicketUrl`).

## Tickets come from the CRISP server

`CrispFpc` pays for a transaction that carries a **ticket**: a single-use voucher signed by the server's operator key, bound to the sending
account and the network, valid until a 10-minute boundary, and signed over the **gas limits** (`maxL2Gas`, `maxDaGas`) the transaction must declare;
`CrispFpc.sponsor(ticket_id, expires_at, max_l2_gas, max_da_gas, signature)` checks them. The app signs nothing. The engine asks the CRISP server
(`POST {server}/voting/remote-input/fee-ticket`):

| Transaction | Request body | What the server checks |
| --- | --- | --- |
| registration | `{ kind: "register", e3Id, account, proof }`: the ZKPassport proof capsule the registration carries (32-byte words, hex) | the proof for this round (real documents only on mainnet); a few tickets per (round, document identifier) |
| ballot or mask | `{ kind: "cast", e3Id, account, tag }`: the tag of the staging pass the server accepted for this ballot | the pass was accepted in staging for that round; a few tickets per pass |

Answers: `200 { ticketId, expiresAt, maxL2Gas, maxDaGas, signature }` (decimal strings); `403` credential refused; `429` a per-credential limit or the round/day budget; `503` the
server has no fee configuration. The engine's error carries the server's reason (`FeeRefusedError`). The server never logs the account,
the IP or the ticket id. The staging pass tag travels in the attestation `stage` returns (`attestation.stagingTag`), which the host keeps with
the ballot, so a resumed ballot asks for its ticket with the same tag.

## One ticket per transaction, from a fresh account

- **A fresh throwaway account per sponsored transaction** (initializerless: nothing deployed, nothing paid). A registration's ZKPassport proof
  is bound to the sender, so the host asks the engine for the account first (`newAccount` → `{ address, keys }`), puts its address in the
  ZKPassport request, keeps its keys with the saved proof (a restart resumes with both; a proof saved without keys is not used), and passes
  them to `register`. A ballot's slot key authorizes the `cast`, so `cast` makes its own account. The ticket is asked for that account only.
- The phone's long-lived account (keystore) is a READER: it simulates views and sends nothing. Nothing stores an account next to a slot.
- **One ticket per transaction**: `transactionClient` returns the client and `pay(request)`; `pay` asks for the ticket once, before the
  transaction is built (a registration: once the proof capsule is built; a cast: before `cast`), and the same ticket pays the simulation and
  the send.
- The diagnostic test transaction is refused where `CrispFpc` pays (it has no credential to ask a ticket with).

## Gas

The ticket fixes the gas limits. The engine declares the ticket's `maxL2Gas` / `maxDaGas` as the transaction's gas limits, teardown 0, and the
fee bids from the FPC's policy (`get_policy`, simulated at connect; its fee caps, priority fee 0), and refuses a ticket above the policy's gas
caps. The operator sizes the limits to the worst real `register*` / `cast` (crisp repo, `extensions/aztec/README.md`).

## Privacy: a trust assumption

Getting a ticket means two kinds of request reach the CRISP server: the registration (with the ZKPassport proof) and, for each ballot or
mask, the staging pass. The server operator, or anyone who controls its reverse proxy, could join the **IP addresses** of those requests
and so tell a ballot sent for the voter's own slot from a mask. The server uses IPs only for in-memory rate limiting and never persists or
logs them (nor the account or the ticket id), but that is a promise of the operator, not something the app can check. Per transaction the
account is fresh and the ticket names only it, so tickets link nothing by themselves. Mitigation, not built yet: an OHTTP relay between
the app and the server. The web app states the same in its About page (`crisp-signal`, `app/src/pages/About.tsx`).

`crisp-fpc.json` is the FPC's contract artifact (`pnpm fpc-artifact <out>` in the crisp repo's `extensions/aztec/sdk`); the wallet needs it to
run the ticket check privately. The server's issuance rules, budgets and the operator runbook: the crisp repo (`extensions/aztec/README.md`,
the server's docs), and crisp-signal's `FEES.md`.
