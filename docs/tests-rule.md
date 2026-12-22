## Tests - coverage follows the risk of the change

The amount of testing follows the risk of the change.
Cover each behaviour whose silent break does real harm; do not list a test for each acceptance criterion.
Ask first: does an existing test already fail when this line breaks?
If yes, add nothing.
Extend an existing scenario or table when the setup is the same; add a new case or file when it is not.
Coverage of a lock, version check or ownership check includes the writer that loses.
A test asserts what shipped code does when it runs: inputs to outputs, side effects, error paths, invariants.
Never assert on test code, docs, comments, source text, config text, or message wording.
Found such a test?
Delete it.
A bug fix follows the same rule.
Prove each new test can fail once: break the guarded line.
Run the tests your change affects.
CI runs the full suite; a repo without CI runs it in the push hook.
Project files may name what is critical there; they do not restate this rule.
