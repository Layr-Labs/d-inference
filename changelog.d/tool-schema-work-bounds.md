### Tool schema normalization has one work budget per call

- Gemma 4's and GPT-OSS's tool renders now draw every tool and every pass of one call, tool by tool, from one 100,000-node budget with a depth limit. Before, GPT-OSS gave each tool and each pass a fresh 100,000 nodes, and Gemma 4's render passes had no bound. A tool the budget no longer covers renders as given. Real tool sets are a small fraction of the budget.
- Each member of a JSON-Schema `type` list now counts against that budget, and a list's union branches are deduplicated in linear time.
- Local `$ref` expansion for tool grammars and tool-call validation now refuses a result deeper than 64 schema levels while it expands; every nested schema and every reference followed counts as one level. A `$ref` longer than 1,024 bytes is no longer followed.
