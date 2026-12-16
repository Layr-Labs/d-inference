### Desktop app checks and bounds what it sends and reads

- The desktop app's main process now checks every action the window asks it to run before
  copying or serializing it: the action must be one the app sends, with only that action's
  fields, each of the expected type, and its strings and lists must fit in the 16 KiB the local
  runtime reads. The posted body is also held to 16 KiB by its exact UTF-8 size. Actions the app
  sends are posted exactly as before.
- Answers from the local runtime's control API are counted in bytes as they arrive, and an answer
  is cancelled as soon as it passes 4 MB instead of being read in full first.
- The Studio's cURL example single-quotes the endpoint address and the JSON body for the shell,
  so a copied command passes them to `curl` exactly as shown.
- The network map groups regions that share a map cell in time linear in their number.
