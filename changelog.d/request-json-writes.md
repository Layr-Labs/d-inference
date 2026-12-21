### Request JSON rewrites

- The provider checks a request value before Foundation's JSON writer writes it back out (`WritableJSON`). Foundation's parser reads a negative number literal past the double range, such as `-1e400`, as negative infinity, and its writer raises an exception for that value which ends the process. The tool-schema repair, the `$ref` resolution, the chat repairs (`developer` role, legacy `function_call`) and the local API's Responses and router rewrites now refuse such a body as malformed, or leave it as sent, instead.
