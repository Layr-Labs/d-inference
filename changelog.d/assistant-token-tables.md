### Assistants with their own token tables are checked against the target's output

- The Inkling 2 DSpark drafter's `markov_w1` table must have a row for every id
  the target samples, and its vocabulary must fit inside the target's output;
  this holds for a drafter from the catalog or the local cache as well as one
  beside the checkpoint. A mismatch serves the target alone
  (`assistant_target_incompatible`).
- An assistant module with its own output head may be no wider than the target's
  own head, not only no wider than its embedding table.
- An assistant whose tables cannot be inspected is refused. Before, one that was
  not a module passed without a check.
