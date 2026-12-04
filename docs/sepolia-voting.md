# Vote in a CRISP round on Sepolia

The **Vote** tab of the app casts a ballot in a round of the Sepolia CRISP program. The phone makes
every proof. The CRISP server sends the ballot to Sepolia, so the voter pays no gas.

## What the app uses

| Item | Value |
|---|---|
| CRISP server | `https://private-crisp.theinterfold.com` |
| `CRISPProgram` (CRISP 0.29.0, unproved test deployment, Avail data availability since 2026-12-04; the mock-verifier program `0xeCA6589a150905E7a52111b18610cb098159bc22` is retired) | `0x1b3a9c730b3D46Db0f9A57938F84cE3B58E49De4` |
| Interfold (v0.20.0) | `0x5611c8aa517FE57D05229Ff94eA37E88b1b8FDDB` |
| Census token (`MockVotingToken`) | `0x9D2Bd658Ab14457f6fffaACc2d5061845Dd22818` |
| Parameter set | `insecure-64` (index 4 in v0.20.0) |
| Census | Merkle tree of the token holders at the request time, constant credits of 1 |

The app reads the chain through the server (`/chain/rpc`), which serves only the contracts of the
program. It needs no RPC key.

## The voter key

The app creates the key on first start. Rust makes the key from the operating system random source
(`generate_voter_key`). The app stores it with `flutter_secure_storage` (Android Keystore, iOS
Keychain). The key never leaves the phone. The voter address shows at the top of the **Vote** tab.

The address is the slot address of the voter. The Merkle census must contain it. Thus the address
must hold the census token when the round is requested.

## What the app does for one ballot

1. Read the round: the server gives the round id and its state. Sepolia gives the stage, the input
   window and the key commitment.
2. Authenticate the committee key. The server gives the key bytes. The app computes the BFV
   commitment of the key (Rust, `committee_key_commitment`) and compares it with the commitment in
   `Interfold.getE3`. The app does not use a key that fails the check.
3. Read the slot head (`state/previous-ciphertext`). For a re-vote, the app checks that the
   ciphertext matches `CRISPProgram.inputCommitmentOf`.
4. Build the census proof from `state/token-holders`. The app compares the Merkle root with
   `CRISPProgram.getRoundData` and stops when they differ.
5. Encrypt the ballot (`prepare_ballot`).
6. Compute the EIP-712 ballot digest (`ballot_digest`), compare it with `CRISPProgram.ballotDigest`,
   and sign it (`sign_ballot`, `attach_signature`).
7. Prove the ballot on the phone: encryption proof, ballot proof, fold proof
   (`prove_full_with_progress`). The screen shows each step.
8. Encode the Solidity envelope (`encode_solidity_proof`) and send it to `voting/broadcast`.
9. Poll `voting/availability/{job}`, `voting/selection` and the transaction receipt. The screen shows
   the Sepolia transaction hash as soon as the relay sends it.
10. When the round is complete, read the tally with `CRISPProgram.decodeTally`.

## Request a test round

Only the owner key of the server can use `/rounds/request`. A test round is thus requested on
`Interfold` directly. This needs Foundry (`cast`), a Sepolia key with ETH and MockUSDC, and the
RPC URL. Never put the key in a repository.

1. Start the app and copy the voter address.
2. Make the voter eligible. The mint call gives 1e9 base units to an account that has none:

   ```sh
   cast send 0x9D2Bd658Ab14457f6fffaACc2d5061845Dd22818 'mint(address,uint256)' $VOTER 0 \
     --rpc-url $RPC --private-key $PRIVATE_KEY
   ```

   Do this before the request. The census reads the balances when the request is mined.
3. Get the fee token. The Interfold protocol faucet (`0x1B4340A65BB669267BF5DE37385B139987C3F09c`,
   `faucet()`) sends 1000 FOLD and 1000 MockUSDC. Approve MockUSDC
   (`0xE2e534F7Cb95777eD870CDCaCb80B1E9E2aD555B`) to Interfold.
4. Choose the window. Voting starts after the request is mined, and the committee DKG takes up to
   1800 s. The program keeps the last 10,800 s of the input window for the VectorX proof of the
   ballots (`availabilityFinalizationWindow`), and a vote needs at least 3600 s. Set `START = now + 240` and
   `END = START + 14500`. The ballots close at `END - 10800`.
5. Quote the fee with `getE3Quote`, then call `request`:

   ```sh
   CUSTOM=$(cast abi-encode 'f(address,uint256,uint256,uint8,uint256,uint256,uint256)' \
     0x9D2Bd658Ab14457f6fffaACc2d5061845Dd22818 1 2 0 1 0 0)
   # bincode of {name: "OpenVM", parallel: false, batch_size: 4}
   CPP=0x06000000000000004f70656e564d0004000000
   CCID=0xd76c4f521394e6cbe1df28036cc5dd5590c6630a403525b5c2b052f9b91507f4
   cast send 0x5611c8aa517FE57D05229Ff94eA37E88b1b8FDDB \
     'request((uint8,uint256[2],address,uint8,bytes,bytes,address,bytes32,uint256))' \
     "(0,[$START,$END],0x1b3a9c730b3D46Db0f9A57938F84cE3B58E49De4,4,$CPP,$CUSTOM,0xE2e534F7Cb95777eD870CDCaCb80B1E9E2aD555B,$CCID,$FEE)" \
     --rpc-url $RPC --private-key $PRIVATE_KEY
   ```

   The tuple is `(committeeSize, inputWindow, e3Program, paramSet, computeProviderParams,
   customParams, expectedFeeToken, expectedCryptoConfigId, maxFee)`. `0` is the minimum committee
   (3 nodes). The custom parameters are the token, the minimum balance (1), the number of options
   (2), the credit mode (0, constant), the credits (1), the census mode (0, token) and the
   voting-power divisor (0). `CCID` is the crypto configuration id of `insecure-64` with the minimum
   committee. `FEE` is the result of `getE3Quote` for the same tuple.
6. Watch the round. `Interfold.getE3Stage` goes from 1 (Requested) to 2 (CommitteeFinalized) after
   about 4 minutes, and to 3 (KeyPublished) when the DKG ends. The DKG must end before the deadline
   (`getDeadlines`, 1800 s after the committee is final). If it does not, the round fails (stage 6).
   The CRISP server answers `state/lite` for the round with "indexed, but verified committee
   public-key bytes are not available" until the key is published. Observed: `rounds/current`
   returned `No current round found` until then.

## Test evidence

Two voters, each generated by the app and kept in its keystore:

- Emulator: `0xa59d1b8e66d3e4459bea570bc49eb5c90772dbd5`. It stayed the same after a restart and an
  `adb install -r`.
- iPhone 17 Pro: `0xa05fa344e3075896c037710b2f9e84f7c34afffd`.

| Step | Result |
|---|---|
| Fund the emulator voter | `MockVotingToken.mint`, tx `0x9fe73bfe93df5a05d317cb99628127fb4cbcd11a0ffb35c9909ad9b710abc8c9`, balance `1000000000` |
| Round 1 | e3 id `…429892`, request tx `0xa715c3814919f89fe3693527cb5909ba146ecb0c9498280b22cb060a158a6fd9`. The DKG never ran and the round failed at its deadline: the testnet ciphernodes and the CRISP servers had lost their WebSocket to the RPC provider. The operator restarted them. |
| Round 2 | e3 id `…429893`, request tx `0x6f8c322ba1ed8beb4205d215ba2bf14fcc2c214996a8c31e0840233c59b94a4d`. The key was published about 21 minutes after the request, and the server activated the round at 14:59 UTC. The emulator was off, so no ballot was cast. |
| Fund the iPhone voter | `MockVotingToken.mint`, tx `0x50afdd18539b3c8554af4ee26dedd3286c9f275e572b67e4f293816ace07afbb`, before the request |
| Round 3 | e3 id `38930326319305342630498894574530831019585153972814617856064346383125355429894`, request tx `0x3eece6dc4512cbb0a74b3b936d9399a9d5865f80450c9b7ee51812722514a48c` (16:44 UTC). Committee at 16:49, key at 17:04, active on the server at 17:04:52. |
| **Ballot cast from the iPhone** | Proven on the iPhone and relayed by the server in two transactions. `publishInput` tx `0xef33a63df23fa70259ca3cfa7891cfb7caa2da9f4c99707a1bddc8c4ea8239db` (5,014,689 gas) verified the fold proof on chain with the `HonkVerifier` `0x6898076f676cf2121465c7989dc417dE7D245D7c` and emitted `InputCommitted` for slot `0xa05f…afffd`. `finalizeInput` tx `0x9f6c90be9e66c66148793559732a6fb046be050c9b538d67e9b8edb755d3e159` (the hash the app shows) recorded the data-availability receipt (mock data availability on this deployment) and emitted `InputPublished` for e3 id `…429894`. |

The app reads the live chain through the server and decodes the round correctly: the tests
`app/test/crisp_chain_test.dart` use responses recorded from Sepolia, and an ad hoc run against the
live server returned the window, the parameter set (degree 64, plaintext modulus 17000000) and the
stage of round 1.

## Run on the emulator

The emulator shares one screen with other apps. Start the app with
`adb shell am start -n com.theinterfold.crisp/.MainActivity`. The app prints its steps to
`adb logcat -s flutter`.
