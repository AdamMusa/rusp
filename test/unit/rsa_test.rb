# Rusp::RSA (lib/rusp/crypto/rsa.rb): private-key signatures against
# known answers made with OpenSSL (PKCS #1 v1.5 is deterministic), PSS
# checked with the verifier, and key parsing (PKCS #8, PKCS #1, refusals).
class RSATest < Rusp::TestCase
  # A throwaway 2048-bit test key (made for this test; it protects nothing).
  PKCS8 = <<~PEM
    -----BEGIN PRIVATE KEY-----
    MIIEvwIBADANBgkqhkiG9w0BAQEFAASCBKkwggSlAgEAAoIBAQCwN/onCs9cphEa
    tKQjh1Q4AVcZV/jWCkbq3H6e6ckQnbgLhXKQIt8uSPmlhaOPnk4msTiItpL/RbP9
    uE4raz2TBP993cUGO8Ou6yVGpn4A+q5jjca9pUEnscbnWyWNWHN3Ddt4eieeVHjn
    cNO3j0od3KLwcI8Wc9P/K7Tr2ecKHwLDJi3IjfyixorFhk/85zuP5pjiN/iXDggO
    JPcXuODbqgzf7RNN4MbTeoL0nJ++VmliIfVuzTVyPB4g9HncPz5slaxkygoUTR9C
    p2kUFI75uoIx163NHT6fhlmaOJ2AZ7AKqf8ff6gpeBRuIrX3qzyJ+z0gSNs1hZkl
    3WBionBdAgMBAAECggEARpNMuSk/rmwGSqtRV7dh+AI1Z32Pt+2qxHJltfCM6f44
    0Uhzfx2wQ+HPNkclICZ3R1DQAxUYH2vDsBiKGiKbqQ+l4buZpqr17s7XgYm5ylub
    z1xfXeHbC/JL5qnfCtKDgAmJPiGyT1umho7uBES7muUcTu7Np+Dg5YAUOCdvvGHO
    xp+3g/DopFKaiwptJ8+W5R+l0SkayfVXvAsPfRoDtctwrsOf1UAXEtl8+QdzTPza
    R4uRb/4Gefy5tBbQb3OyuR+BCrr2oDgPhzlgDI024iGcMihQjZUoUQ4vuKCSIT6B
    3XLsHdxCKjoYODNLoNY9CbMoRWUVbdYvI7XtYklCgwKBgQDvdrB+pkEGNkF0UoTY
    OSu6Xkh/OuUR/vYoTu36QzJfXhYGdiOB4bm83sqHOfPPjGqTnxrDZJ1W3DdcBDD2
    EB7TDf/zB47fdvt9/xMRbhG38X0PuIIxZtW9/2cEjvdzehhjwvanKHJrwagX/oue
    aBGJzSuCWEN6zREaEOJGkBCOIwKBgQC8YzlYCk7oVn6X4k5RLtxDlv95E7VP6OSt
    UE1aBX8rFTxgjSPffTs14CQ4WcVS55M7u9Jn5aCHv06oP5Z2zGm+Ov9oyjCu3N1f
    eaIcg878tLK3v8Ww2pSh8hHV9ww3Pz+M2PBtjl2jGmcb+GjUMYuvFKXZZD79uY1/
    z0I4mNavfwKBgQCxA+4IUWHz85uDH5TwOaLni9bPpnu7R9wzg9VLkOzlrqldcWti
    Ebi5s3/HYsGmhUgrhAvGsNPWZ8fMj5SZ8OS4Y7r2rnmhG1VhmHNCCTmz3iHywxQK
    7NfIMcq3he/KP1FUPcUTYETk/y0BP7t6B7gfQ7mMCy8m0fx4Zk6+lrSGPQKBgQCm
    50Xz0VYtlAweZnq6hEjTfSEkVSiq/owzXNTbL8mGEw9l/0XMCHh/9/A/GJGxLMgO
    AQ6dzByYiA6ZE5Ur9ViuGDkWzyOomLdskiflGYY176XzE+2DDXTnsb7JkVH6VIfq
    Mn14oswk6Ax4BHJjpO27lRCG9MC2LEHH/YkO+aIi4wKBgQCxR3PUcg/2ZslUw/Qy
    HeW+l10gAbgQNItqoLk1nzgOZ6uIP4n2TDEgKcgw5TgEvH7lAlq/eHpJytR5n+8V
    PK9tZn/PmxcMvCqQOYCJhp7Km8vLvAGG6z5wt7Zv2K61poLBMdgpmLS+BE7L1dy1
    6WAMVOKW/4R9fy91gawz9KNchw==
    -----END PRIVATE KEY-----
  PEM
  PKCS1 = <<~PEM
    -----BEGIN RSA PRIVATE KEY-----
    MIIEpQIBAAKCAQEAsDf6JwrPXKYRGrSkI4dUOAFXGVf41gpG6tx+nunJEJ24C4Vy
    kCLfLkj5pYWjj55OJrE4iLaS/0Wz/bhOK2s9kwT/fd3FBjvDruslRqZ+APquY43G
    vaVBJ7HG51sljVhzdw3beHonnlR453DTt49KHdyi8HCPFnPT/yu069nnCh8CwyYt
    yI38osaKxYZP/Oc7j+aY4jf4lw4IDiT3F7jg26oM3+0TTeDG03qC9JyfvlZpYiH1
    bs01cjweIPR53D8+bJWsZMoKFE0fQqdpFBSO+bqCMdetzR0+n4ZZmjidgGewCqn/
    H3+oKXgUbiK196s8ifs9IEjbNYWZJd1gYqJwXQIDAQABAoIBAEaTTLkpP65sBkqr
    UVe3YfgCNWd9j7ftqsRyZbXwjOn+ONFIc38dsEPhzzZHJSAmd0dQ0AMVGB9rw7AY
    ihoim6kPpeG7maaq9e7O14GJucpbm89cX13h2wvyS+ap3wrSg4AJiT4hsk9bpoaO
    7gREu5rlHE7uzafg4OWAFDgnb7xhzsaft4Pw6KRSmosKbSfPluUfpdEpGsn1V7wL
    D30aA7XLcK7Dn9VAFxLZfPkHc0z82keLkW/+Bnn8ubQW0G9zsrkfgQq69qA4D4c5
    YAyNNuIhnDIoUI2VKFEOL7igkiE+gd1y7B3cQio6GDgzS6DWPQmzKEVlFW3WLyO1
    7WJJQoMCgYEA73awfqZBBjZBdFKE2Dkrul5IfzrlEf72KE7t+kMyX14WBnYjgeG5
    vN7Khznzz4xqk58aw2SdVtw3XAQw9hAe0w3/8weO33b7ff8TEW4Rt/F9D7iCMWbV
    vf9nBI73c3oYY8L2pyhya8GoF/6LnmgRic0rglhDes0RGhDiRpAQjiMCgYEAvGM5
    WApO6FZ+l+JOUS7cQ5b/eRO1T+jkrVBNWgV/KxU8YI0j3307NeAkOFnFUueTO7vS
    Z+Wgh79OqD+Wdsxpvjr/aMowrtzdX3miHIPO/LSyt7/FsNqUofIR1fcMNz8/jNjw
    bY5doxpnG/ho1DGLrxSl2WQ+/bmNf89COJjWr38CgYEAsQPuCFFh8/Obgx+U8Dmi
    54vWz6Z7u0fcM4PVS5Ds5a6pXXFrYhG4ubN/x2LBpoVIK4QLxrDT1mfHzI+UmfDk
    uGO69q55oRtVYZhzQgk5s94h8sMUCuzXyDHKt4Xvyj9RVD3FE2BE5P8tAT+7ege4
    H0O5jAsvJtH8eGZOvpa0hj0CgYEApudF89FWLZQMHmZ6uoRI030hJFUoqv6MM1zU
    2y/JhhMPZf9FzAh4f/fwPxiRsSzIDgEOncwcmIgOmROVK/VYrhg5Fs8jqJi3bJIn
    5RmGNe+l8xPtgw1057G+yZFR+lSH6jJ9eKLMJOgMeARyY6Ttu5UQhvTAtixBx/2J
    DvmiIuMCgYEAsUdz1HIP9mbJVMP0Mh3lvpddIAG4EDSLaqC5NZ84DmeriD+J9kwx
    ICnIMOU4BLx+5QJav3h6ScrUeZ/vFTyvbWZ/z5sXDLwqkDmAiYaeypvLy7wBhus+
    cLe2b9iutaaCwTHYKZi0vgROy9XctelgDFTilv+EfX8vdYGsM/SjXIc=
    -----END RSA PRIVATE KEY-----
  PEM
  MSG = "Facet RSA known-answer test" # the exact bytes OpenSSL signed for SIG256/SIG512
  SIG256 = "58c83871ab91ed050b68447b7803132a4cf4275effd5b2a11966256b36c38d88498bbb4fd062510ddaec831b990eb2d1054385ba62a135919208b955ef3c351ee811322613433e2b1aa7224ee9f97947d7cb337a79cb2ee4c5ccdacec95da9b7e95992704f701b43ddcf7bff78c159191387faf8868f3da6409faf5d43f9c49f2779da799b6387d103ff745355028aa587ee3cf8291ca84fe6091d1e93d861da6b90d6cb006ff319cee3195e49b60f9a862c17fd74d8965821efcfe01637a965e4731d210496254c10ae3db3cfe66a519cd953d48b317c00259f1381c90884eed8a611a8c4cea1b473cab4c5a9fd62f5a6252a033f0974a9e0a42c7efec27326"
  SIG512 = "5186dbb7afd4bc959f8c94159745030b00c13a09feb84d8ff1ada0e36f2fb57f4d5121ee91fd161725192dd908ebd84d9bd236d3ad513e932cc2e247b4b668931810592d48839b3a976449c07f2bc8b5ef0fcb72af026a980ef084d5ae29dab1335d7bbb266efcf7604ba26faffcd36542047d00a80b05e9fa5b7b4fe29230452558650adac93027a83f712b8a729b79b7c62288ca80b6c9f6e6d6d80c538473fb30e12e3797fdb1f9b1c286fdffbf28cedb31a9d52c1565322e23ceb2e3e3097756192eebee58d753e6e8b611591542d956bae31af1ddb9a893c161ae0b07c54c961fadaac0c59b66d265d3339f57b4a8f0cb12a6d84a307ec7cfba4855fe40"

  def test_pkcs1_v15_known_answers
    key = Rusp::RSA::PrivateKey.from_pem(PKCS8)
    assert_equal 2048, key.bits
    assert_equal SIG256, Rusp::X509.hex(key.sign_pkcs1(Rusp::RSA::SHA256, MSG))
    assert_equal SIG512, Rusp::X509.hex(key.sign_pkcs1(Rusp::RSA::SHA512, MSG))
    # again: the blinding pair has moved on, the signature must not
    assert_equal SIG256, Rusp::X509.hex(key.sign_pkcs1(Rusp::RSA::SHA256, MSG))
    k1 = Rusp::RSA::PrivateKey.from_pem(PKCS1)
    assert_equal SIG256, Rusp::X509.hex(k1.sign_pkcs1(Rusp::RSA::SHA256, MSG))
  end

  def test_many_signatures_stay_correct_across_blinding_refreshes
    key = Rusp::RSA::PrivateKey.from_pem(PKCS8)
    pub = key.public_key
    i = 0
    while i < 40
      m = "message #{i}"
      assert Rusp::X509.verify(pub, Rusp::X509::RSA_PKCS1, Rusp::X509::SHA256, m, key.sign_pkcs1(Rusp::RSA::SHA256, m))
      i += 1
    end
  end

  def test_pss_signatures_verify
    key = Rusp::RSA::PrivateKey.from_pem(PKCS8)
    s1 = key.sign_pss(Rusp::RSA::SHA256, MSG)
    s2 = key.sign_pss(Rusp::RSA::SHA256, MSG)
    refute_equal s1, s2 # a random salt each time
    assert Rusp::X509.verify(key.public_key, Rusp::X509::RSA_PSS, Rusp::X509::SHA256, MSG, s1)
    assert Rusp::X509.verify(key.public_key, Rusp::X509::RSA_PSS, Rusp::X509::SHA256, MSG, s2)
    refute Rusp::X509.verify(key.public_key, Rusp::X509::RSA_PSS, Rusp::X509::SHA256, MSG + "x", s1)
    s3 = key.sign_pss(Rusp::RSA::SHA384, MSG)
    assert Rusp::X509.verify(key.public_key, Rusp::X509::RSA_PSS, Rusp::X509::SHA384, MSG, s3)
  end

  def test_bad_keys_are_refused
    assert_raises(Rusp::RSA::Error) { Rusp::RSA::PrivateKey.from_pem("no key here") }
    assert_raises(Rusp::RSA::Error) { Rusp::RSA::PrivateKey.from_pem("-----BEGIN PRIVATE KEY-----\nMIIB\n-----END PRIVATE KEY-----\n") }
    assert_raises(Rusp::RSA::Error) { Rusp::RSA::PrivateKey.from_der("\x30\x03\x02\x01\x00".b) }
    assert_raises(Rusp::RSA::Error) { Rusp::RSA::PrivateKey.from_pem("-----BEGIN ENCRYPTED PRIVATE KEY-----\nAAAA\n-----END ENCRYPTED PRIVATE KEY-----\n") }
    # a key whose CRT values do not match its modulus fails the check, never answers a wrong signature
    good = Rusp::RSA::PrivateKey.from_pem(PKCS8)
    f = [good.n_bytes, good.e_bytes, "\x01".b, "\x07".b * 128, "\x0b".b * 128, "\x03".b * 128, "\x05".b * 128, "\x09".b * 128]
    bad = Rusp::RSA::PrivateKey.new(f)
    assert_raises(Rusp::RSA::Error) { bad.sign_pkcs1(Rusp::RSA::SHA256, MSG) }
  end
end
