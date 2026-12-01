### Update archives over 4 GiB are refused

The provider's updater, used by `darkbloom update` and the automatic update, refuses a release archive larger than
4 GiB before hashing or extracting it. An archive whose server declares a larger size is not downloaded, a download
stops and is deleted as soon as it passes 4 GiB, and an archive whose size can't be read is refused too.
