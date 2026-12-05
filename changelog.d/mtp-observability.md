### MTP observability

- Each MTP engine's load line for the switches turned on for its slot, `engine_v2: <model> SDK feature defaults on: …`, now also reaches the serve log (stderr) and names the model type. On the local server it was logged only to the unified log, where an info line is not kept. Constraint spans turned on by a model type (the tool argument grammar's types, Qwen4-35B-A3B among them) appear in no other line.
- `/metrics` adds `mtp_controller_fallbacks_total{model,reason}`: the MTP controller's per-reason plan counts. `reason="ineligible"` counts the decode steps that a row which cannot draft (for example one inside a held tool-call frame) kept plain.
