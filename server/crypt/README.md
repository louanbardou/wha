# Encryption at rest (optional, not applied by default)
One LUKS2 volume per account. Nothing is encrypted until you run these commands on the server.
1. `sudo python3 /opt/wha/crypt/wha_crypt.py install` (boot unit, account erasure hook)
2. `python3 wha_crypt.py plan`, then for each target `migrate <name> --apply` (the recovery passphrase is read on stdin;
   keep it somewhere else). Do one account first, reboot the server and check, then the others.
3. `finalize <name>` only once a reboot went well (removes the clear copy). `rollback <name>` goes back.

A new account is not encrypted by itself: run `migrate` for it. A Secure Boot / firmware change may need `recover <name>`.
Tests (synthetic data, on the server): `sudo bash test_wha_crypt.sh`
