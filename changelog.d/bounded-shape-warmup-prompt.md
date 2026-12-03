### Shorter prompt preparation during startup warmup

- The provider prepares long synthetic kernel warmup inputs from a short tokenized passage. On Gemma, rendering and tokenizing the full synthetic chat could delay the local listener beyond the warmup budget.
