import Foundation

/// The certificate authority keys a coordinator certificate must chain to.
///
/// Each is a root's DER SubjectPublicKeyInfo, kept whole so the provider
/// verifies the issuing signature itself (`CoordinatorCertificatePath`), with
/// its `pin-sha256` digest beside it. The coordinators' certificates come from
/// Let's Encrypt today (ISRG roots); the Sectigo roots, which issue ZeroSSL's
/// ACME certificates, are the backup a coordinator can move to without a
/// provider release. Rotating these keys is a release:
/// `docs/architecture/security/encryption.md` → Coordinator connection.
enum CoordinatorPinnedAuthorities {
    struct Authority: Sendable {
        let name: String
        /// Base64 SHA-256 of `key.element`.
        let digest: String
        let key: SubjectPublicKey
        /// The authority that issues the coordinators' certificates today, or a backup.
        let isBackup: Bool
    }

    static let all: [Authority] = entries.map { name, digest, spki, isBackup in
        Authority(name: name, digest: digest, key: SubjectPublicKey(element: Data(base64Encoded: spki)!)!, isBackup: isBackup)
    }

    private static let entries: [(String, String, String, Bool)] = [
        // RSA 4096, ISRG (Let's Encrypt)
        ("ISRG Root X1", "C5+lpZ7tcVwmwQIMcRtPbsQtWLABXhQzejna0wHFr8M=",
         "MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAregkc/QUN/ObnitXKByHvty33ziQjG485legePd1wqL+9Wpu9gBP" +
         "KNveaIZsRJO2sWP9FBJrvx/S6jGbIX7RMzy6SPXded+zuP8S8SGaS8GKhnFpSmZmbI9+PHC/rSkiBvPkwOaAruJLj7eZfpQD" +
         "n9NHl3yZSCNT6DiuTwpvgy7RSVeMgHS22i/QOI17A3AhG3XyMDz6j67d2mOr6xZPwo4RS37PC+j/tXcu9LJ7SuBMEiUMcI0D" +
         "KaDhUyTsE9nuGb8Qs0qMP4mjYVHerIcHlPRjcewu4m9bmIHhiVw0eWx27zuQYnnm26SaLybF0BDhDt7ZEI4W+7f3qPfH5QIH" +
         "mI82CJXn4jeWDTZ1nvsOcrEdm7wD+UkF2IHdBbQq1kHprAF2lQoP2N/VvRIfNS8oF2zSmMGoCWR3bkc3us6sWV5onX9y1onF" +
         "BkEpPlk+3Sb1JMkRp1qjTEAfRqGZtac6UW6GO559cqcSBXhZ7T5ReBULA4+N0C8Fsj57ShxLcwUS/Mbq4FATfEOTdLPKdOeO" +
         "HwEI0DDUW3E2tAe6wTAwXEi3gjuYpn1giqKjKYLMur2DBBuigwNBodYF8RvCtvCofIY7RqhIKojcdpp2vx9qpT0Zj+s482Te" +
         "yCsNCij/99viFULUItAnXeF5/hjncIitTubZizrG3SdRbv+8ZPUzQ08CAwEAAQ==",
         false),
        // ECDSA P-384, ISRG (Let's Encrypt)
        ("ISRG Root X2", "diGVwiVYbubAI3RW4hB9xU8e/CH2GnkuvVFZE8zmgzI=",
         "MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEzZvVn4CDCuwJSvMWSj5cz3es3mcFDR0HttwW+1qLFNvicWDEukWVEYmO6gbf9yoW" +
         "HKS5xcUy4APgHoIYOIvXRdgKam7mAHf7AlF9ItgKbppbd9/w+kHsOdx1ymgHDB/q",
         false),
        // ECDSA P-384, ISRG (Let's Encrypt), signs today's YE intermediates
        ("ISRG Root YE", "sCkq5UWXjg+7mKu9lMhhYF5bGLsy7VI/UNW3tccdR7w=",
         "MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEPBL/q+GtxWpxsGj7CB0jd/Cf3HsM0kk5j+VM62LS+TC5E3ztGESFMfXsTtfIWNaw" +
         "9iEg+3/DM6rFN3Zv7hkk3L0gPThjLAX1TnNqwNXIZI0StU23Py5IaHmLNbzuPvsZ",
         false),
        // RSA 4096, ISRG (Let's Encrypt)
        ("ISRG Root YR", "fk6IOKit1ild5647BH06ujSIq5XbCgqlbYl6ANhhi88=",
         "MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEA28Ymc3vwJMl1Yvf54Z+ws3lOs0Emz5Uf2FFepFvDG72wY2IHQEPV" +
         "9w7FtJRAIkgzXETXcNv7kLDXDSzQQFiy+4g//qOgXTDxy4iZuBHU4aBhtJDg6nMj4MbxIa5OVwTzvc4JL6SHeyuWjq+Xjczk" +
         "4mDgB6jWx8enqRMkOgiIUE0kBj44p9f8VS9gq6GNP6ejj2Waqa6lIEjk+QFCKqsQa1ZTm7FT9xBYca7yNKMUHOdmq9s08sxc" +
         "wsXEJvdZN+skFdeOq9Yb6/huPPGON4C06VTupqtEO807IC5BguWf3Tgz59orHyGcsKknXlmpoSBw2Vj70wxZwLnK8vYDaPeX" +
         "37Zu6CBlf504T3XNiYh1rBO9Jm5W+VtGsCUvEgHqnAwGOd5cKNhDz7cEIKOyxtI2llTeFNwEN2F8CUQOVivqkRq2cx2YNPkG" +
         "qcoL3Zt3QSEzV9sseKgtxwsK6J69PxmQ+FmursyKLuA1cBxQQBHz6XNhqX73NODsLkMAvJU54b8Kp9EAyfUpIcJHQ1IDo/y2" +
         "f+YZGWcJy3mu1UIudXJJWlTofWoaDcOBM66yR/x5qFMyJhsjl7M8mY7l6u1qWyRDW62nvj54PL3Y8jh+0cpNur0haEfhhkqH" +
         "dackQi36hC+Vhltjy2kSugqsUHo8UbOskgNHK2zgeq+4fnZEWPbO/8ECAwEAAQ==",
         false),
        // ECDSA P-384, Sectigo (ZeroSSL)
        ("Sectigo Public Server Authentication Root E46", "sLVjNUaFYfW7n6EtgBeEpjOlcnBdNPMrZDRF36iwBdE=",
         "MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEdvqZqW4g7fnXd+MHO6jbPV846KtVplZP1kjq7H8tqsOyxXnsmWF/EHnHAlr5BDf1" +
         "NDUrd85/II9SowCJ7NWnom1b40uSk6CA9QGU3PBoBx7N7v4lUrUgQxwb/usZzkOj",
         true),
        // RSA 4096, Sectigo (ZeroSSL)
        ("Sectigo Public Server Authentication Root R46", "Douxi77vs4G+Ib/BogbTFymEYq0QSFXwSgVCaZcI09Q=",
         "MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAk77VNlJ12AEjoBxHQknuY7a3If3EldVIKyZ8FFMQ2nn9K7ctpNQs" +
         "+uoy3UnCub0PSD17WphUr55dMXRPB/xQId2kz2hPGxJjbSWZTCqZ80gwYfqBfB6nCErcPiscHxhMcao1jK34bug7StnllALW" +
         "iYQTqm3ITzPMUJY3kjPcX4jnn1TZSPCYQ9Zm/Z8XOEPFAVEL1+MjDxRdWxTnS77d9MjaAzfR1jmhIVEwg7Bt1zBOlluR8HAk" +
         "q79FgWRDDb0hOi886Z4NyyC1QifM2m+b7mQwkDnNk2WBITG1I1AzNyLjOO34MTDMRf5i+dFdMnlCh99qzFYZQE3Oqrv5tXZJ" +
         "lPEn+JGlg+UGs2MOgNzgElWApjtmtDmHLcjw0NEU6eQNTQ72XVdyxTscR1ad4tX7gWGMzE2AkDRbt9cUddzYBEifwMEoiLTp" +
         "HMqnsfFWt3tJTFnlIBWohAIp+jiUaZpJBo/NH3kUFxIMg3reH7GX7vmXeCikyESS6X0mBaZYcpt5E9gRX67FOGI0aLKGMI74" +
         "kGGeMmz1BzbNokxu7Io27fLmmRVEcMN8vJw5wLTha/eDJSNX2RKA5UnwdQ/vjescm1QotCE8/HwK/+97a3X/ix2gGQWr+vgr" +
         "gULoOLq7+6r9PeDzyt9Ol5cp7fMYVumllqy9w5CYsuD5otSmR0N8bc8CAwEAAQ==",
         true),
        // ECDSA P-384, Sectigo (ZeroSSL)
        ("USERTrust ECC Certification Authority", "ICGRfpgmOUXIWcQ/HXPLQTkFPEFPoDyjvH7ohhQpjzs=",
         "MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEGqxUWqn5aCPnetUkb1PGWthLq8bVttHmc3Gu3ZzWDGH926CJA7gFFOxXzu5dP+Ih" +
         "s8731Ip54KODfi2X0GHE8ZncJZFjq38wo7Rw4sehM5zzvy5cU7Ffs30yf4o043l5",
         true),
        // RSA 4096, Sectigo (ZeroSSL)
        ("USERTrust RSA Certification Authority", "x4QzPSC810K5/cMjb05Qm4k3Bw5zBn4lTdO/nEW/Td4=",
         "MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAgBJlFzYOw9sIs9CsVw127c0n00ytUINh4qogTQktZAnczomfzD2p" +
         "7PbPwdzx07HWezcoEStH2jnGvDoZtF+mvX2do2NCtnbyqTsrkfjib9DsFiCQCT7i6HTJGLSR1GJk23+jBvGIGGqQIjy8/hPw" +
         "hxR79uQfjtTkUcYRZ0YIUcuGFFQ/vDP+fmyc/xadGL1RjjWmp2bIcmfbIWax1Jt4A8BQOujM8Ny8nkz+rwWWNR9XWrf/zvk9" +
         "tyy29lTdyOcSOk2uTIq3XJq0tyA9yn8iNK5+O2hmAUTnAU5GU5szYPeUvlM3kHND8zLDU+/bqv50TmnHa4xgk97Exwzf4TKu" +
         "zJM7UXiVZ4vuPVb+DNBpDxsP8yUmazNt925H+nND5X4OpWaxKXwyhGNVicQNwZNUMBkTrNN9N6frXTpsNVzbQdcS2qlJC9/Y" +
         "gIoJk2KOtWbPJYjNhLixP6Q5D9kCnusSTJV882sFqV4Wg8y4Z+LoE53MW4LTTLPtW//e5XOsIzstAL81VXQJSdhJWBp/kjbm" +
         "UZIO8yZ9HE0XvMnsQybQv0FfQKlERPSZ51eHnlAfV1SoPv10Yy+xUGUJ5lhCLkMaTLTwJUdZ+gQek9QmRkpQgbLevni3/GcV" +
         "4clXhB4PY9bpYrrWX1Uu6lzGKAgEJTm4Diup8kyXHAc/DVL17e8vgg8CAwEAAQ==",
         true),
    ]
}
