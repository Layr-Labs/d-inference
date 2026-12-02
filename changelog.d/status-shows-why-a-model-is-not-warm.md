### Status shows why an advertised model is not warm

- `darkbloom status` adds "Last unloaded:" with each advertised model that is not warm, why the daemon last unloaded it (idle timeout, every model slot in use for another load, memory needed to load another model, room for a selected model, an Autopilot command, or an older Autopilot build retired) and how long ago.
- When more models are advertised than `max_model_slots` allows (3 by default), status says that at most that many can be warm at once. Always Ready turns off only the idle timeout.
- Each unload also writes one public notice line naming the cause only, never the model, so a support report shows it.
