// Computes the values `rust/src/tests.rs` pins for the Ethereum side of a ballot, with the web SDK
// and viem, so the native core is checked against what the web client sends:
//   cd scripts && npm install && node ethereum-fixtures.mjs ../rust/testdata/ethereum.json
import { writeFileSync } from 'node:fs'
import { bytesToHex, hashTypedData, keccak256 } from 'viem'
import { privateKeyToAddress } from 'viem/accounts'
import { encodeSolidityProof } from '@crisp-e3/sdk'
import { ZKInputsGenerator } from '@crisp-e3/zk-inputs'

const out = process.argv[2]
const hex = (bytes) => bytesToHex(bytes)

// encodeSolidityProof: a proof whose length is not a multiple of 32 and a ciphertext of an odd
// length, so both paddings are exercised.
const word = (n) => `0x${BigInt(n).toString(16).padStart(64, '0')}`
const slot = '0xa59d1b8e66d3e4459bea570bc49eb5c90772dbd5'
const commitment = '0x1f4c0b9e8d7a6c5b4a39281706f5e4d3c2b1a09f8e7d6c5b4a39281706f5e4d3'
const publicInputs = [word(11), word(22), word(33), word(slot), word(55), word(1), word(2), commitment, word(99)]
const proof = Uint8Array.from({ length: 4_101 }, (_, i) => (i * 7 + 3) % 256)
const encryptedVote = Uint8Array.from({ length: 1_037 }, (_, i) => (i * 13 + 5) % 256)
const envelope = encodeSolidityProof({ publicInputs, proof, encryptedVote, parentIndexPlusOne: 5 })

// The digest a voter signs: viem's EIP-712 hash of CRISPProgram's Ballot type on Sepolia.
const program = '0xeCA6589a150905E7a52111b18610cb098159bc22'
const e3Id = 38930326319305342630498894574530831019585153972814617856064346383125355429892n
const digest = hashTypedData({
  domain: { name: 'CRISP', version: '1', chainId: 11155111, verifyingContract: program },
  types: {
    Ballot: [
      { name: 'e3Id', type: 'uint256' },
      { name: 'slot', type: 'address' },
      { name: 'ciphertextCommitment', type: 'bytes32' },
    ],
  },
  primaryType: 'Ballot',
  message: { e3Id, slot, ciphertextCommitment: commitment },
})

// Commitments of a committee key and of a ciphertext, from the wasm the SDK uses.
const generator = ZKInputsGenerator.fromPreset('insecure-64')
const { publicKey } = generator.generateKeys()
const ciphertext = generator.encryptVote(publicKey, BigInt64Array.from([1n, 0n]))

const privateKey = '0x04da7c413e00d26569910a463c51ab514dca3bc5168c5ceb174b361cd33f9ecc'

writeFileSync(
  out,
  JSON.stringify(
    {
      envelope: {
        public_inputs: publicInputs,
        proof: hex(proof),
        encrypted_vote: hex(encryptedVote),
        parent_index_plus_one: 5,
        encoded: envelope,
        ciphertext_hash: keccak256(encryptedVote),
      },
      ballot_digest: { chain_id: 11155111, program, e3_id: e3Id.toString(), slot, ct_commitment: commitment, digest },
      insecure_64: {
        public_key: hex(publicKey),
        public_key_commitment: hex(generator.computePkCommitment(publicKey)),
        ciphertext: hex(ciphertext),
        ciphertext_commitment: hex(generator.computeCtCommitment(ciphertext)),
      },
      voter: { private_key: privateKey, address: privateKeyToAddress(privateKey) },
    },
    null,
    2,
  ),
)
console.log('wrote', out)
