### Serving off the internal disk: status says what to move

When the coordinator does not route work to a provider because it runs off the Mac's internal disk, `darkbloom status` and `darkbloom doctor` now say so in words: whether it is the Darkbloom executable or a library it loaded, and on what kind of volume (never a path or a volume name). They also say that installing Darkbloom in /Applications on the internal disk fixes it, and that model files can stay on an external disk. Before, they showed only the reason code.
