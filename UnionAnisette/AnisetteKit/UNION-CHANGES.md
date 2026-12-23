AnisetteKit (AGPL-3.0, by Magesh K), copied from github.com/mahee96/AnisetteKit
at db8b41022697b6c19be8a5f01a1ce834145a2a26. Union's changes:

- AnisetteClient: when Apple's finish-provisioning step or end_provision fails,
  the ADI session is ended (cancel_provision_*). Without this every later
  attempt in the same launch fails with -45063 "Pending ADI session".
- Package.swift: test target removed.
- reset_emulator_uc / anisetteKitResetEmulator(): drop the Unicorn VM after a
  failed provisioning (and on Union's reset), since cancelling the session
  alone still left -45063.
- AnisetteClient.createRequest: provisioning requests send isideload's
  anisette-v3 header set (MD-LU = sha256(identifier), lowercase device ID,
  Xcode/App-Info headers, no routing/serial/locale/time zone).
