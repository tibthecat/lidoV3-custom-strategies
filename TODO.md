# TODO

## Switch deploy recipes from raw PRIVATE_KEY to an encrypted keystore

Do this before deploying production contracts (not needed for Hoodi test deployments).

Currently `justfile`'s `_script-flags` recipe takes `deployer`/`private_key` and interpolates
`--private-key {{private_key}}` straight into the forge command, sourced from `PRIVATE_KEY` in
`.env`. `set quiet := true` was added to stop `just` from echoing that raw command line to the
terminal, but the key still exists in plaintext in `.env` and briefly appears as a CLI arg in the
process list while the command runs.

Switch to Foundry's encrypted keystore instead:

```bash
cast wallet import deployer --interactive
```

This prompts for the private key once (not echoed, not written to shell history) and encrypts it
under `~/.foundry/keystores/deployer`, gated by a password entered at runtime.

Then update `_script-flags` (and its call sites) in `justfile` to pass `--account deployer`
instead of `--private-key {{private_key}}`, and drop `PRIVATE_KEY` from `.env` entirely.
