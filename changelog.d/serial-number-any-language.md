### A Mac in any language reports its serial number from the fallback read

- When `ioreg` gives no serial number, the provider now reads it from `system_profiler`'s JSON report, whose
  `serial_number` key is the same in every language, instead of the text report, which labels it in the Mac's
  language. A missing or malformed value is still not reported.
