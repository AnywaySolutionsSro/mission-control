# Doctor fixtures

Made-up agent config for the doctor's redacted readers (`Tests/MCHostTests/Doctor/`).
Every value that looks like a credential is invented and holds the word `FAKE`, so a test can
assert that no output holds it. `__PROJECT__` is replaced by the temporary project's path.
`DoctorHome` copies these into a temporary home; no test reads a real home folder.
