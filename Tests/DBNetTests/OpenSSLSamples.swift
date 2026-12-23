import Foundation

/// Files that a current OpenSSL writes and the one of macOS cannot: its key derivation uses SHA-2. They were made once for these tests, and
/// protect nothing. Their passphrase is `TestCertificates.passphrase`.
enum OpenSSLSamples {
    /// The secret of all of them.
    static let secret = "6ffca013d2b02af105b23e7640762be91ad837a7153f7d744a6a56108798347d"

    /// `openssl pkcs8 -topk8`, with SHA-256 and AES-256.
    static let sha256 = """
    -----BEGIN ENCRYPTED PRIVATE KEY-----
    MIH0MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBBh68c7/RHKLlgS7X9h
    GrvaAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQG8gVZqERDsiUSyKA
    3u9xggSBkCk1mkGk4KBV1er688nO02MalRcv/aLnnf5xwTZpdnyYU1PxHxs+/ZUC
    qUkzFe74Ujf2eEHDU4mtjyYlleaFufvsiFUQtNjUp4j20pWb5gOC85VL6bw6T94W
    Jxsu/SWY9F8wN/IFhSrT2yYM9ffVLFZDfXW/DGTuLNPf2enYyiLCvs5y6/skdMHI
    tUED6a696g==
    -----END ENCRYPTED PRIVATE KEY-----
    """

    /// With SHA-512 and AES-192.
    static let sha512 = """
    -----BEGIN ENCRYPTED PRIVATE KEY-----
    MIH0MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBCpZUA020VcstKEitUC
    x342AgIIADAMBggqhkiG9w0CCwUAMB0GCWCGSAFlAwQBFgQQN5Mj2wJXIxOCEdAo
    R9qf+ASBkOGR8eLnrai2SSEMCpTxyMC+bigYwiqlrw3fNe3eX8OciJE4KBXni4xy
    zzkUH3vQBxQFGFhvCk33rl8FLJYg0w5dBTlNjnnmES70SZqp1B7/qE74+7gRoRl2
    8+2MNdUWhTt/mOffQzhQXAloEUyLCTkgccSpjAtaf60zgjs9uk/haCAcIP095/H3
    62Bkubp+uw==
    -----END ENCRYPTED PRIVATE KEY-----
    """

    /// `-scrypt`, which is not supported.
    static let scrypt = """
    -----BEGIN ENCRYPTED PRIVATE KEY-----
    MIHsMFcGCSqGSIb3DQEFDTBKMCkGCSsGAQQB2kcECzAcBBBzo9VhDvDc7ZHU5lgg
    fizAAgJAAAIBCAIBATAdBglghkgBZQMEASoEEDiDI6j+qjV8wio5b/AgDyMEgZAc
    geivtOaIDBHFgZZNC+u+keC+4ByDOeySnLWw16erqveyprPHZ99mMcfi5j21l/x6
    sfqWDh1cIBxE+vEp90t2/CO4QLsklc7KOCj5CCZRXz75t2eQUx9+S7+5b9IECAqu
    0/5ysNlwX9ruxyTc4bv/WBXEWbb6Wwb+6dxLu44XJ0kVFE5ZSFPO3l3ClXu7uck=
    -----END ENCRYPTED PRIVATE KEY-----
    """

    /// `openssl pkcs12 -export`, with a self-signed certificate.
    static let pkcs12 = Data(base64Encoded: """
    MIIDtAIBAzCCA2IGCSqGSIb3DQEHAaCCA1MEggNPMIIDSzCCAfoGCSqGSIb3DQEHBqCCAeswggHnAgEAMIIB4AYJKoZIhvcNAQcBMF8GCSqGSIb3DQEFDTBS\
    MDEGCSqGSIb3DQEFDDAkBBA7ke95OSTZqFll2d4iR7i4AgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQBH9qVpRrCnbk9xCSuj975ICCAXDMLryN\
    A7xRZ4C0sXiPQGn80ITEDagvhAeqjxe96TFpAMelNOjQUgjksj40OAtyP3W44Rvsd+bh2bIsJwYhIxahljcBJJfAIZx1WmDKYlizFQxY0UBr7rMp7lDteRIL\
    U5EKQnwb4b8EywXqGJF7RDA0sWNaXILti98HpSc4VqIbQ5qHj4Ubai+7nmj4O+FMnCrqtDd5G8egcU1FBysAfsIz0lQ8y9YqdrqW2C6Nlf73cx2d5/4WH+vq\
    8HsJ7S2fTrqMyNJBL3/quPTL9wHpaZGNUUvhVrLNBDWiz1/aHWW6/LDFemsiKNyJBDL+P4SrHXCBF9+GqQP6qyZ5J7rMsanmiqtXJu8PLAHKSjSYAieyAw+p\
    KHeKuo1ReCneeMT4yzJ6uP6dVN35jLp2SLCigeX1LGPGIoECk5nX8lf7EuvfE/eLuJObmXb3b/lIQ2MhOU6CjsDnBvhtA+saMhJeXnfN03J1MZe0JI973NNq\
    Szcc0zCCAUkGCSqGSIb3DQEHAaCCAToEggE2MIIBMjCCAS4GCyqGSIb3DQEMCgECoIH3MIH0MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBDqhe0G\
    bcMSU7ZwEwlVMQYXAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQ1c/SINr1UJBSG+QXQiSdJQSBkCQpSQ+YKh+Jq/6ChCFvnbwWAiYj9fIRrcVt\
    zyY/SXgLbqNpJI5scfy8S8kqmKPCI2HqGAr8NirHIywFTSoeCJJdDqEQapBOZXXv3jZLk15cQtAdHuyIX2/x2VVRF0gbza74FMFOS9OmB0EVj/MEhc61LKTC\
    hxBGG6vemKSJHdtw7eN+1Bkcq5qnBLgzLMc+bDElMCMGCSqGSIb3DQEJFTEWBBQVPqNfN14dTj2fAKOM6xN0YTeTCzBJMDEwDQYJYIZIAWUDBAIBBQAEIHHo\
    nn321udsGcr6tvRSmIteB9Pdg/paNNYdhbucdmI4BBDoqPhHee7XDe9c5912/B6wAgIIAA==
    """)
}
