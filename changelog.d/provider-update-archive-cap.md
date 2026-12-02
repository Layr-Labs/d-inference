### Update archives over 4 GiB are refused

The provider's updater, used by `darkbloom update` and the automatic update, refuses a release archive larger than
4 GiB, and deletes it, before hashing or extracting it.
