# Testing

<!-- agent-rule-id: global-testing-practices -->

- Add tests for new or changed executable behavior. Validate docs, config,
  schemas, and generated artifacts with the closest applicable check.
- Before writing tests, identify boundaries, missing data, error paths,
  concurrency, and invalid inputs. Give each edge case its own test.
- For async or process tests, poll the observable condition with a
  bounded deadline. Avoid guessed sleeps and report diagnostic state on timeout.
- Before committing in a GitHub repo, run locally reproducible
  `.github/workflows/` steps, including tests, lint, and type checks. Skip
  CI-only infrastructure such as deployment, secrets, and OS matrix variants.
