# bcrypt (Provos & Mazieres, "A Future-Adaptable Password Scheme", 1999),
# in the format has_secure_password stores and the bcrypt gem reads:
#
#   Rusp::BCrypt.create("secret")            # -> "$2a$12$<22-char salt><31-char hash>"
#   Rusp::BCrypt.verify("secret", digest)    # -> true / false
#
# The EksBlowfish core is C (Spinel FFI), as in the bcrypt gem: in compiled
# Ruby a cost-12 hash would take seconds. Blowfish's initial P-array and
# S-boxes are the hexadecimal digits of pi. Verified against the OpenBSD
# test vectors and the bcrypt gem (test/http_feature_test.rb).
#
# Loading this file also makes Rusp::SecurePassword write bcrypt digests
# (cost 12, RUSP_BCRYPT_COST to change) and verify bcrypt as well as the
# older "pbkdf2$..." digests, so existing users keep logging in.
require_relative "secure_random"

module Rusp
  module BCrypt
    ffi_source <<-C
      #include <stdint.h>
      #include <string.h>
      static const uint32_t rusp_bf_P[18] = {0x243f6a88,0x85a308d3,0x13198a2e,0x03707344,0xa4093822,0x299f31d0,0x082efa98,0xec4e6c89,0x452821e6,0x38d01377,0xbe5466cf,0x34e90c6c,0xc0ac29b7,0xc97c50dd,0x3f84d5b5,0xb5470917,0x9216d5d9,0x8979fb1b};
      static const uint32_t rusp_bf_S0[256] = {
        0xd1310ba6,0x98dfb5ac,0x2ffd72db,0xd01adfb7,0xb8e1afed,0x6a267e96,0xba7c9045,0xf12c7f99,
        0x24a19947,0xb3916cf7,0x0801f2e2,0x858efc16,0x636920d8,0x71574e69,0xa458fea3,0xf4933d7e,
        0x0d95748f,0x728eb658,0x718bcd58,0x82154aee,0x7b54a41d,0xc25a59b5,0x9c30d539,0x2af26013,
        0xc5d1b023,0x286085f0,0xca417918,0xb8db38ef,0x8e79dcb0,0x603a180e,0x6c9e0e8b,0xb01e8a3e,
        0xd71577c1,0xbd314b27,0x78af2fda,0x55605c60,0xe65525f3,0xaa55ab94,0x57489862,0x63e81440,
        0x55ca396a,0x2aab10b6,0xb4cc5c34,0x1141e8ce,0xa15486af,0x7c72e993,0xb3ee1411,0x636fbc2a,
        0x2ba9c55d,0x741831f6,0xce5c3e16,0x9b87931e,0xafd6ba33,0x6c24cf5c,0x7a325381,0x28958677,
        0x3b8f4898,0x6b4bb9af,0xc4bfe81b,0x66282193,0x61d809cc,0xfb21a991,0x487cac60,0x5dec8032,
        0xef845d5d,0xe98575b1,0xdc262302,0xeb651b88,0x23893e81,0xd396acc5,0x0f6d6ff3,0x83f44239,
        0x2e0b4482,0xa4842004,0x69c8f04a,0x9e1f9b5e,0x21c66842,0xf6e96c9a,0x670c9c61,0xabd388f0,
        0x6a51a0d2,0xd8542f68,0x960fa728,0xab5133a3,0x6eef0b6c,0x137a3be4,0xba3bf050,0x7efb2a98,
        0xa1f1651d,0x39af0176,0x66ca593e,0x82430e88,0x8cee8619,0x456f9fb4,0x7d84a5c3,0x3b8b5ebe,
        0xe06f75d8,0x85c12073,0x401a449f,0x56c16aa6,0x4ed3aa62,0x363f7706,0x1bfedf72,0x429b023d,
        0x37d0d724,0xd00a1248,0xdb0fead3,0x49f1c09b,0x075372c9,0x80991b7b,0x25d479d8,0xf6e8def7,
        0xe3fe501a,0xb6794c3b,0x976ce0bd,0x04c006ba,0xc1a94fb6,0x409f60c4,0x5e5c9ec2,0x196a2463,
        0x68fb6faf,0x3e6c53b5,0x1339b2eb,0x3b52ec6f,0x6dfc511f,0x9b30952c,0xcc814544,0xaf5ebd09,
        0xbee3d004,0xde334afd,0x660f2807,0x192e4bb3,0xc0cba857,0x45c8740f,0xd20b5f39,0xb9d3fbdb,
        0x5579c0bd,0x1a60320a,0xd6a100c6,0x402c7279,0x679f25fe,0xfb1fa3cc,0x8ea5e9f8,0xdb3222f8,
        0x3c7516df,0xfd616b15,0x2f501ec8,0xad0552ab,0x323db5fa,0xfd238760,0x53317b48,0x3e00df82,
        0x9e5c57bb,0xca6f8ca0,0x1a87562e,0xdf1769db,0xd542a8f6,0x287effc3,0xac6732c6,0x8c4f5573,
        0x695b27b0,0xbbca58c8,0xe1ffa35d,0xb8f011a0,0x10fa3d98,0xfd2183b8,0x4afcb56c,0x2dd1d35b,
        0x9a53e479,0xb6f84565,0xd28e49bc,0x4bfb9790,0xe1ddf2da,0xa4cb7e33,0x62fb1341,0xcee4c6e8,
        0xef20cada,0x36774c01,0xd07e9efe,0x2bf11fb4,0x95dbda4d,0xae909198,0xeaad8e71,0x6b93d5a0,
        0xd08ed1d0,0xafc725e0,0x8e3c5b2f,0x8e7594b7,0x8ff6e2fb,0xf2122b64,0x8888b812,0x900df01c,
        0x4fad5ea0,0x688fc31c,0xd1cff191,0xb3a8c1ad,0x2f2f2218,0xbe0e1777,0xea752dfe,0x8b021fa1,
        0xe5a0cc0f,0xb56f74e8,0x18acf3d6,0xce89e299,0xb4a84fe0,0xfd13e0b7,0x7cc43b81,0xd2ada8d9,
        0x165fa266,0x80957705,0x93cc7314,0x211a1477,0xe6ad2065,0x77b5fa86,0xc75442f5,0xfb9d35cf,
        0xebcdaf0c,0x7b3e89a0,0xd6411bd3,0xae1e7e49,0x00250e2d,0x2071b35e,0x226800bb,0x57b8e0af,
        0x2464369b,0xf009b91e,0x5563911d,0x59dfa6aa,0x78c14389,0xd95a537f,0x207d5ba2,0x02e5b9c5,
        0x83260376,0x6295cfa9,0x11c81968,0x4e734a41,0xb3472dca,0x7b14a94a,0x1b510052,0x9a532915,
        0xd60f573f,0xbc9bc6e4,0x2b60a476,0x81e67400,0x08ba6fb5,0x571be91f,0xf296ec6b,0x2a0dd915,
        0xb6636521,0xe7b9f9b6,0xff34052e,0xc5855664,0x53b02d5d,0xa99f8fa1,0x08ba4799,0x6e85076a};
      static const uint32_t rusp_bf_S1[256] = {
        0x4b7a70e9,0xb5b32944,0xdb75092e,0xc4192623,0xad6ea6b0,0x49a7df7d,0x9cee60b8,0x8fedb266,
        0xecaa8c71,0x699a17ff,0x5664526c,0xc2b19ee1,0x193602a5,0x75094c29,0xa0591340,0xe4183a3e,
        0x3f54989a,0x5b429d65,0x6b8fe4d6,0x99f73fd6,0xa1d29c07,0xefe830f5,0x4d2d38e6,0xf0255dc1,
        0x4cdd2086,0x8470eb26,0x6382e9c6,0x021ecc5e,0x09686b3f,0x3ebaefc9,0x3c971814,0x6b6a70a1,
        0x687f3584,0x52a0e286,0xb79c5305,0xaa500737,0x3e07841c,0x7fdeae5c,0x8e7d44ec,0x5716f2b8,
        0xb03ada37,0xf0500c0d,0xf01c1f04,0x0200b3ff,0xae0cf51a,0x3cb574b2,0x25837a58,0xdc0921bd,
        0xd19113f9,0x7ca92ff6,0x94324773,0x22f54701,0x3ae5e581,0x37c2dadc,0xc8b57634,0x9af3dda7,
        0xa9446146,0x0fd0030e,0xecc8c73e,0xa4751e41,0xe238cd99,0x3bea0e2f,0x3280bba1,0x183eb331,
        0x4e548b38,0x4f6db908,0x6f420d03,0xf60a04bf,0x2cb81290,0x24977c79,0x5679b072,0xbcaf89af,
        0xde9a771f,0xd9930810,0xb38bae12,0xdccf3f2e,0x5512721f,0x2e6b7124,0x501adde6,0x9f84cd87,
        0x7a584718,0x7408da17,0xbc9f9abc,0xe94b7d8c,0xec7aec3a,0xdb851dfa,0x63094366,0xc464c3d2,
        0xef1c1847,0x3215d908,0xdd433b37,0x24c2ba16,0x12a14d43,0x2a65c451,0x50940002,0x133ae4dd,
        0x71dff89e,0x10314e55,0x81ac77d6,0x5f11199b,0x043556f1,0xd7a3c76b,0x3c11183b,0x5924a509,
        0xf28fe6ed,0x97f1fbfa,0x9ebabf2c,0x1e153c6e,0x86e34570,0xeae96fb1,0x860e5e0a,0x5a3e2ab3,
        0x771fe71c,0x4e3d06fa,0x2965dcb9,0x99e71d0f,0x803e89d6,0x5266c825,0x2e4cc978,0x9c10b36a,
        0xc6150eba,0x94e2ea78,0xa5fc3c53,0x1e0a2df4,0xf2f74ea7,0x361d2b3d,0x1939260f,0x19c27960,
        0x5223a708,0xf71312b6,0xebadfe6e,0xeac31f66,0xe3bc4595,0xa67bc883,0xb17f37d1,0x018cff28,
        0xc332ddef,0xbe6c5aa5,0x65582185,0x68ab9802,0xeecea50f,0xdb2f953b,0x2aef7dad,0x5b6e2f84,
        0x1521b628,0x29076170,0xecdd4775,0x619f1510,0x13cca830,0xeb61bd96,0x0334fe1e,0xaa0363cf,
        0xb5735c90,0x4c70a239,0xd59e9e0b,0xcbaade14,0xeecc86bc,0x60622ca7,0x9cab5cab,0xb2f3846e,
        0x648b1eaf,0x19bdf0ca,0xa02369b9,0x655abb50,0x40685a32,0x3c2ab4b3,0x319ee9d5,0xc021b8f7,
        0x9b540b19,0x875fa099,0x95f7997e,0x623d7da8,0xf837889a,0x97e32d77,0x11ed935f,0x16681281,
        0x0e358829,0xc7e61fd6,0x96dedfa1,0x7858ba99,0x57f584a5,0x1b227263,0x9b83c3ff,0x1ac24696,
        0xcdb30aeb,0x532e3054,0x8fd948e4,0x6dbc3128,0x58ebf2ef,0x34c6ffea,0xfe28ed61,0xee7c3c73,
        0x5d4a14d9,0xe864b7e3,0x42105d14,0x203e13e0,0x45eee2b6,0xa3aaabea,0xdb6c4f15,0xfacb4fd0,
        0xc742f442,0xef6abbb5,0x654f3b1d,0x41cd2105,0xd81e799e,0x86854dc7,0xe44b476a,0x3d816250,
        0xcf62a1f2,0x5b8d2646,0xfc8883a0,0xc1c7b6a3,0x7f1524c3,0x69cb7492,0x47848a0b,0x5692b285,
        0x095bbf00,0xad19489d,0x1462b174,0x23820e00,0x58428d2a,0x0c55f5ea,0x1dadf43e,0x233f7061,
        0x3372f092,0x8d937e41,0xd65fecf1,0x6c223bdb,0x7cde3759,0xcbee7460,0x4085f2a7,0xce77326e,
        0xa6078084,0x19f8509e,0xe8efd855,0x61d99735,0xa969a7aa,0xc50c06c2,0x5a04abfc,0x800bcadc,
        0x9e447a2e,0xc3453484,0xfdd56705,0x0e1e9ec9,0xdb73dbd3,0x105588cd,0x675fda79,0xe3674340,
        0xc5c43465,0x713e38d8,0x3d28f89e,0xf16dff20,0x153e21e7,0x8fb03d4a,0xe6e39f2b,0xdb83adf7};
      static const uint32_t rusp_bf_S2[256] = {
        0xe93d5a68,0x948140f7,0xf64c261c,0x94692934,0x411520f7,0x7602d4f7,0xbcf46b2e,0xd4a20068,
        0xd4082471,0x3320f46a,0x43b7d4b7,0x500061af,0x1e39f62e,0x97244546,0x14214f74,0xbf8b8840,
        0x4d95fc1d,0x96b591af,0x70f4ddd3,0x66a02f45,0xbfbc09ec,0x03bd9785,0x7fac6dd0,0x31cb8504,
        0x96eb27b3,0x55fd3941,0xda2547e6,0xabca0a9a,0x28507825,0x530429f4,0x0a2c86da,0xe9b66dfb,
        0x68dc1462,0xd7486900,0x680ec0a4,0x27a18dee,0x4f3ffea2,0xe887ad8c,0xb58ce006,0x7af4d6b6,
        0xaace1e7c,0xd3375fec,0xce78a399,0x406b2a42,0x20fe9e35,0xd9f385b9,0xee39d7ab,0x3b124e8b,
        0x1dc9faf7,0x4b6d1856,0x26a36631,0xeae397b2,0x3a6efa74,0xdd5b4332,0x6841e7f7,0xca7820fb,
        0xfb0af54e,0xd8feb397,0x454056ac,0xba489527,0x55533a3a,0x20838d87,0xfe6ba9b7,0xd096954b,
        0x55a867bc,0xa1159a58,0xcca92963,0x99e1db33,0xa62a4a56,0x3f3125f9,0x5ef47e1c,0x9029317c,
        0xfdf8e802,0x04272f70,0x80bb155c,0x05282ce3,0x95c11548,0xe4c66d22,0x48c1133f,0xc70f86dc,
        0x07f9c9ee,0x41041f0f,0x404779a4,0x5d886e17,0x325f51eb,0xd59bc0d1,0xf2bcc18f,0x41113564,
        0x257b7834,0x602a9c60,0xdff8e8a3,0x1f636c1b,0x0e12b4c2,0x02e1329e,0xaf664fd1,0xcad18115,
        0x6b2395e0,0x333e92e1,0x3b240b62,0xeebeb922,0x85b2a20e,0xe6ba0d99,0xde720c8c,0x2da2f728,
        0xd0127845,0x95b794fd,0x647d0862,0xe7ccf5f0,0x5449a36f,0x877d48fa,0xc39dfd27,0xf33e8d1e,
        0x0a476341,0x992eff74,0x3a6f6eab,0xf4f8fd37,0xa812dc60,0xa1ebddf8,0x991be14c,0xdb6e6b0d,
        0xc67b5510,0x6d672c37,0x2765d43b,0xdcd0e804,0xf1290dc7,0xcc00ffa3,0xb5390f92,0x690fed0b,
        0x667b9ffb,0xcedb7d9c,0xa091cf0b,0xd9155ea3,0xbb132f88,0x515bad24,0x7b9479bf,0x763bd6eb,
        0x37392eb3,0xcc115979,0x8026e297,0xf42e312d,0x6842ada7,0xc66a2b3b,0x12754ccc,0x782ef11c,
        0x6a124237,0xb79251e7,0x06a1bbe6,0x4bfb6350,0x1a6b1018,0x11caedfa,0x3d25bdd8,0xe2e1c3c9,
        0x44421659,0x0a121386,0xd90cec6e,0xd5abea2a,0x64af674e,0xda86a85f,0xbebfe988,0x64e4c3fe,
        0x9dbc8057,0xf0f7c086,0x60787bf8,0x6003604d,0xd1fd8346,0xf6381fb0,0x7745ae04,0xd736fccc,
        0x83426b33,0xf01eab71,0xb0804187,0x3c005e5f,0x77a057be,0xbde8ae24,0x55464299,0xbf582e61,
        0x4e58f48f,0xf2ddfda2,0xf474ef38,0x8789bdc2,0x5366f9c3,0xc8b38e74,0xb475f255,0x46fcd9b9,
        0x7aeb2661,0x8b1ddf84,0x846a0e79,0x915f95e2,0x466e598e,0x20b45770,0x8cd55591,0xc902de4c,
        0xb90bace1,0xbb8205d0,0x11a86248,0x7574a99e,0xb77f19b6,0xe0a9dc09,0x662d09a1,0xc4324633,
        0xe85a1f02,0x09f0be8c,0x4a99a025,0x1d6efe10,0x1ab93d1d,0x0ba5a4df,0xa186f20f,0x2868f169,
        0xdcb7da83,0x573906fe,0xa1e2ce9b,0x4fcd7f52,0x50115e01,0xa70683fa,0xa002b5c4,0x0de6d027,
        0x9af88c27,0x773f8641,0xc3604c06,0x61a806b5,0xf0177a28,0xc0f586e0,0x006058aa,0x30dc7d62,
        0x11e69ed7,0x2338ea63,0x53c2dd94,0xc2c21634,0xbbcbee56,0x90bcb6de,0xebfc7da1,0xce591d76,
        0x6f05e409,0x4b7c0188,0x39720a3d,0x7c927c24,0x86e3725f,0x724d9db9,0x1ac15bb4,0xd39eb8fc,
        0xed545578,0x08fca5b5,0xd83d7cd3,0x4dad0fc4,0x1e50ef5e,0xb161e6f8,0xa28514d9,0x6c51133c,
        0x6fd5c7e7,0x56e14ec4,0x362abfce,0xddc6c837,0xd79a3234,0x92638212,0x670efa8e,0x406000e0};
      static const uint32_t rusp_bf_S3[256] = {
        0x3a39ce37,0xd3faf5cf,0xabc27737,0x5ac52d1b,0x5cb0679e,0x4fa33742,0xd3822740,0x99bc9bbe,
        0xd5118e9d,0xbf0f7315,0xd62d1c7e,0xc700c47b,0xb78c1b6b,0x21a19045,0xb26eb1be,0x6a366eb4,
        0x5748ab2f,0xbc946e79,0xc6a376d2,0x6549c2c8,0x530ff8ee,0x468dde7d,0xd5730a1d,0x4cd04dc6,
        0x2939bbdb,0xa9ba4650,0xac9526e8,0xbe5ee304,0xa1fad5f0,0x6a2d519a,0x63ef8ce2,0x9a86ee22,
        0xc089c2b8,0x43242ef6,0xa51e03aa,0x9cf2d0a4,0x83c061ba,0x9be96a4d,0x8fe51550,0xba645bd6,
        0x2826a2f9,0xa73a3ae1,0x4ba99586,0xef5562e9,0xc72fefd3,0xf752f7da,0x3f046f69,0x77fa0a59,
        0x80e4a915,0x87b08601,0x9b09e6ad,0x3b3ee593,0xe990fd5a,0x9e34d797,0x2cf0b7d9,0x022b8b51,
        0x96d5ac3a,0x017da67d,0xd1cf3ed6,0x7c7d2d28,0x1f9f25cf,0xadf2b89b,0x5ad6b472,0x5a88f54c,
        0xe029ac71,0xe019a5e6,0x47b0acfd,0xed93fa9b,0xe8d3c48d,0x283b57cc,0xf8d56629,0x79132e28,
        0x785f0191,0xed756055,0xf7960e44,0xe3d35e8c,0x15056dd4,0x88f46dba,0x03a16125,0x0564f0bd,
        0xc3eb9e15,0x3c9057a2,0x97271aec,0xa93a072a,0x1b3f6d9b,0x1e6321f5,0xf59c66fb,0x26dcf319,
        0x7533d928,0xb155fdf5,0x03563482,0x8aba3cbb,0x28517711,0xc20ad9f8,0xabcc5167,0xccad925f,
        0x4de81751,0x3830dc8e,0x379d5862,0x9320f991,0xea7a90c2,0xfb3e7bce,0x5121ce64,0x774fbe32,
        0xa8b6e37e,0xc3293d46,0x48de5369,0x6413e680,0xa2ae0810,0xdd6db224,0x69852dfd,0x09072166,
        0xb39a460a,0x6445c0dd,0x586cdecf,0x1c20c8ae,0x5bbef7dd,0x1b588d40,0xccd2017f,0x6bb4e3bb,
        0xdda26a7e,0x3a59ff45,0x3e350a44,0xbcb4cdd5,0x72eacea8,0xfa6484bb,0x8d6612ae,0xbf3c6f47,
        0xd29be463,0x542f5d9e,0xaec2771b,0xf64e6370,0x740e0d8d,0xe75b1357,0xf8721671,0xaf537d5d,
        0x4040cb08,0x4eb4e2cc,0x34d2466a,0x0115af84,0xe1b00428,0x95983a1d,0x06b89fb4,0xce6ea048,
        0x6f3f3b82,0x3520ab82,0x011a1d4b,0x277227f8,0x611560b1,0xe7933fdc,0xbb3a792b,0x344525bd,
        0xa08839e1,0x51ce794b,0x2f32c9b7,0xa01fbac9,0xe01cc87e,0xbcc7d1f6,0xcf0111c3,0xa1e8aac7,
        0x1a908749,0xd44fbd9a,0xd0dadecb,0xd50ada38,0x0339c32a,0xc6913667,0x8df9317c,0xe0b12b4f,
        0xf79e59b7,0x43f5bb3a,0xf2d519ff,0x27d9459c,0xbf97222c,0x15e6fc2a,0x0f91fc71,0x9b941525,
        0xfae59361,0xceb69ceb,0xc2a86459,0x12baa8d1,0xb6c1075e,0xe3056a0c,0x10d25065,0xcb03a442,
        0xe0ec6e0e,0x1698db3b,0x4c98a0be,0x3278e964,0x9f1f9532,0xe0d392df,0xd3a0342b,0x8971f21e,
        0x1b0a7441,0x4ba3348c,0xc5be7120,0xc37632d8,0xdf359f8d,0x9b992f2e,0xe60b6f47,0x0fe3f11d,
        0xe54cda54,0x1edad891,0xce6279cf,0xcd3e7e6f,0x1618b166,0xfd2c1d05,0x848fd2c5,0xf6fb2299,
        0xf523f357,0xa6327623,0x93a83531,0x56cccd02,0xacf08162,0x5a75ebb5,0x6e163697,0x88d273cc,
        0xde966292,0x81b949d0,0x4c50901b,0x71c65614,0xe6c6c7bd,0x327a140a,0x45e1d006,0xc3f27b9a,
        0xc9aa53fd,0x62a80f00,0xbb25bfe2,0x35bdd2f6,0x71126905,0xb2040222,0xb6cbcf7c,0xcd769c2b,
        0x53113ec0,0x1640e3d3,0x38abbd60,0x2547adf0,0xba38209c,0xf746ce76,0x77afa1c5,0x20756060,
        0x85cbfe4e,0x8ae88dd8,0x7aaaf9b0,0x4cf9aa7e,0x1948c25c,0x02fb8a8c,0x01c36ae4,0xd6ebe1f9,
        0x90d4f869,0xa65cdea0,0x3f09252d,0xc208e69f,0xb74e6132,0xce77e25b,0x578fdfe3,0x3ac372e6};

      typedef struct { uint32_t P[18]; uint32_t S[4][256]; } rusp_bf_ctx;

      #define RUSP_BF_F(c, x) ((((c)->S[0][(x) >> 24] + (c)->S[1][((x) >> 16) & 0xff]) ^ \
                                 (c)->S[2][((x) >> 8) & 0xff]) + (c)->S[3][(x) & 0xff])

      static void rusp_bf_encipher(const rusp_bf_ctx *c, uint32_t *xl, uint32_t *xr) {
        uint32_t l = *xl, r = *xr;
        l ^= c->P[0];
        for (int i = 1; i <= 16; i += 2) {
          r ^= RUSP_BF_F(c, l) ^ c->P[i];
          l ^= RUSP_BF_F(c, r) ^ c->P[i + 1];
        }
        *xl = r ^ c->P[17];
        *xr = l;
      }

      static uint32_t rusp_bf_word(const uint8_t *data, int len, int *pos) {
        uint32_t w = 0;
        for (int i = 0; i < 4; i++) {
          if (*pos >= len) *pos = 0;
          w = (w << 8) | data[*pos];
          (*pos)++;
        }
        return w;
      }

      /* ExpandKey(state, salt, key); salt == NULL is ExpandKey(state, 0, key). */
      static void rusp_bf_expand(rusp_bf_ctx *c, const uint8_t *salt, int saltlen,
                                  const uint8_t *key, int keylen) {
        int kp = 0, sp = 0;
        uint32_t l = 0, r = 0;
        for (int i = 0; i < 18; i++) c->P[i] ^= rusp_bf_word(key, keylen, &kp);
        for (int i = 0; i < 18; i += 2) {
          if (salt) { l ^= rusp_bf_word(salt, saltlen, &sp); r ^= rusp_bf_word(salt, saltlen, &sp); }
          rusp_bf_encipher(c, &l, &r);
          c->P[i] = l; c->P[i + 1] = r;
        }
        for (int b = 0; b < 4; b++)
          for (int i = 0; i < 256; i += 2) {
            if (salt) { l ^= rusp_bf_word(salt, saltlen, &sp); r ^= rusp_bf_word(salt, saltlen, &sp); }
            rusp_bf_encipher(c, &l, &r);
            c->S[b][i] = l; c->S[b][i + 1] = r;
          }
      }

      static const char rusp_bc64[] = "./ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";

      static int rusp_bc64_val(char ch) {
        for (int i = 0; i < 64; i++) if (rusp_bc64[i] == ch) return i;
        return -1;
      }

      /* bcrypt's base64 (no padding): decodes `outlen` bytes. */
      static int rusp_bc64_decode(const char *in, uint8_t *out, int outlen) {
        int o = 0, i = 0;
        while (o < outlen) {
          int c1 = rusp_bc64_val(in[i]), c2 = rusp_bc64_val(in[i + 1]);
          if (c1 < 0 || c2 < 0) return -1;
          out[o++] = (uint8_t)((c1 << 2) | ((c2 & 0x30) >> 4));
          if (o >= outlen) break;
          int c3 = rusp_bc64_val(in[i + 2]);
          if (c3 < 0) return -1;
          out[o++] = (uint8_t)(((c2 & 0x0f) << 4) | ((c3 & 0x3c) >> 2));
          if (o >= outlen) break;
          int c4 = rusp_bc64_val(in[i + 3]);
          if (c4 < 0) return -1;
          out[o++] = (uint8_t)(((c3 & 0x03) << 6) | c4);
          i += 4;
        }
        return 0;
      }

      static int rusp_bc64_encode(const uint8_t *in, int len, char *out) {
        int o = 0, i = 0;
        while (i < len) {
          int c1 = in[i++];
          out[o++] = rusp_bc64[c1 >> 2];
          c1 = (c1 & 0x03) << 4;
          if (i >= len) { out[o++] = rusp_bc64[c1]; break; }
          int c2 = in[i++];
          c1 |= c2 >> 4;
          out[o++] = rusp_bc64[c1];
          c1 = (c2 & 0x0f) << 2;
          if (i >= len) { out[o++] = rusp_bc64[c1]; break; }
          c2 = in[i++];
          c1 |= c2 >> 6;
          out[o++] = rusp_bc64[c1];
          out[o++] = rusp_bc64[c2 & 0x3f];
        }
        return o;
      }

      /* setting: "$2a$NN$" + 22 salt chars (minor a, b or y). Writes the
         60-character hash into out; returns 60, or -1 for a bad setting. */
      intptr_t rusp_bcrypt(const char *pw, intptr_t pwlen, const char *setting, void *out) {
        if (strlen(setting) < 29 || setting[0] != '$' || setting[1] != '2' || setting[3] != '$' || setting[6] != '$')
          return -1;
        char minor = setting[2];
        if (minor != 'a' && minor != 'b' && minor != 'y') return -1;
        if (setting[4] < '0' || setting[4] > '9' || setting[5] < '0' || setting[5] > '9') return -1;
        int cost = (setting[4] - '0') * 10 + (setting[5] - '0');
        if (cost < 4 || cost > 31) return -1;
        uint8_t salt[16];
        if (rusp_bc64_decode(setting + 7, salt, 16) != 0) return -1;

        /* The key is the password and its NUL, at most 72 bytes. */
        uint8_t key[73];
        int keylen = pwlen > 72 ? 72 : (int)pwlen;
        memcpy(key, pw, (size_t)keylen);
        if (keylen < 72) key[keylen++] = 0;

        /* (the initial tables copied from the constants on every call, no
           shared state: a lazily filled static, flagged before its stores
           were visible to another thread, could start a hash from zeroed
           boxes; this runs on the event loops' and the CPU pool's threads) */
        rusp_bf_ctx c;
        memcpy(c.P, rusp_bf_P, sizeof rusp_bf_P);
        memcpy(c.S[0], rusp_bf_S0, sizeof rusp_bf_S0);
        memcpy(c.S[1], rusp_bf_S1, sizeof rusp_bf_S1);
        memcpy(c.S[2], rusp_bf_S2, sizeof rusp_bf_S2);
        memcpy(c.S[3], rusp_bf_S3, sizeof rusp_bf_S3);
        rusp_bf_expand(&c, salt, 16, key, keylen);
        uint64_t rounds = (uint64_t)1 << cost;
        for (uint64_t i = 0; i < rounds; i++) {
          rusp_bf_expand(&c, NULL, 0, key, keylen);
          rusp_bf_expand(&c, NULL, 0, salt, 16);
        }
        static const char *magic = "OrpheanBeholderScryDoubt";
        uint32_t cdata[6];
        int mp = 0;
        for (int i = 0; i < 6; i++) cdata[i] = rusp_bf_word((const uint8_t *)magic, 24, &mp);
        for (int i = 0; i < 64; i++)
          for (int j = 0; j < 6; j += 2) rusp_bf_encipher(&c, &cdata[j], &cdata[j + 1]);
        uint8_t ct[24];
        for (int i = 0; i < 6; i++) {
          ct[4 * i] = (uint8_t)(cdata[i] >> 24); ct[4 * i + 1] = (uint8_t)(cdata[i] >> 16);
          ct[4 * i + 2] = (uint8_t)(cdata[i] >> 8); ct[4 * i + 3] = (uint8_t)cdata[i];
        }
        char *o = out;
        memcpy(o, setting, 7);
        rusp_bc64_encode(salt, 16, o + 7);
        rusp_bc64_encode(ct, 23, o + 29);
        memset(&c, 0, sizeof c); memset(key, 0, sizeof key);
        return 60;
      }

      /* ---- SHA-256 and PBKDF2-HMAC-SHA256, for the older pbkdf2$ digests ---- */
      static const uint32_t rusp_k256[64] = {
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};
      typedef struct { uint32_t h[8]; uint8_t buf[64]; uint64_t len; int n; } rusp_sha256;
      #define RUSP_ROR(x, n) (((x) >> (n)) | ((x) << (32 - (n))))
      static void rusp_sha256_block(rusp_sha256 *s, const uint8_t *p) {
        uint32_t w[64], a, b, c, d, e, f, g, h;
        for (int i = 0; i < 16; i++) w[i] = (uint32_t)p[4*i] << 24 | (uint32_t)p[4*i+1] << 16 | (uint32_t)p[4*i+2] << 8 | p[4*i+3];
        for (int i = 16; i < 64; i++) {
          uint32_t s0 = RUSP_ROR(w[i-15], 7) ^ RUSP_ROR(w[i-15], 18) ^ (w[i-15] >> 3);
          uint32_t s1 = RUSP_ROR(w[i-2], 17) ^ RUSP_ROR(w[i-2], 19) ^ (w[i-2] >> 10);
          w[i] = w[i-16] + s0 + w[i-7] + s1;
        }
        a = s->h[0]; b = s->h[1]; c = s->h[2]; d = s->h[3]; e = s->h[4]; f = s->h[5]; g = s->h[6]; h = s->h[7];
        for (int i = 0; i < 64; i++) {
          uint32_t t1 = h + (RUSP_ROR(e, 6) ^ RUSP_ROR(e, 11) ^ RUSP_ROR(e, 25)) + ((e & f) ^ (~e & g)) + rusp_k256[i] + w[i];
          uint32_t t2 = (RUSP_ROR(a, 2) ^ RUSP_ROR(a, 13) ^ RUSP_ROR(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
          h = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
        }
        s->h[0] += a; s->h[1] += b; s->h[2] += c; s->h[3] += d; s->h[4] += e; s->h[5] += f; s->h[6] += g; s->h[7] += h;
      }
      static void rusp_sha256_init(rusp_sha256 *s) {
        static const uint32_t iv[8] = {0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};
        memcpy(s->h, iv, sizeof iv); s->len = 0; s->n = 0;
      }
      static void rusp_sha256_update(rusp_sha256 *s, const uint8_t *p, size_t n) {
        s->len += n;
        while (n > 0) {
          size_t k = 64 - (size_t)s->n; if (k > n) k = n;
          memcpy(s->buf + s->n, p, k); s->n += (int)k; p += k; n -= k;
          if (s->n == 64) { rusp_sha256_block(s, s->buf); s->n = 0; }
        }
      }
      static void rusp_sha256_final(rusp_sha256 *s, uint8_t *out) {
        uint64_t bits = s->len * 8; uint8_t pad = 0x80, z = 0, lb[8];
        rusp_sha256_update(s, &pad, 1);
        while (s->n != 56) rusp_sha256_update(s, &z, 1);
        for (int i = 0; i < 8; i++) lb[i] = (uint8_t)(bits >> (56 - 8 * i));
        rusp_sha256_update(s, lb, 8);
        for (int i = 0; i < 8; i++) { out[4*i] = (uint8_t)(s->h[i] >> 24); out[4*i+1] = (uint8_t)(s->h[i] >> 16); out[4*i+2] = (uint8_t)(s->h[i] >> 8); out[4*i+3] = (uint8_t)s->h[i]; }
      }
      /* PBKDF2-HMAC-SHA256 for one 32-byte block (dklen <= 32). */
      intptr_t rusp_pbkdf2_sha256(const char *pw, intptr_t pwlen, const char *salt, intptr_t saltlen, intptr_t iters, void *out, intptr_t dklen) {
        uint8_t k[64], ip[64], op[64], u[32], t[32], hk[32];
        rusp_sha256 s, si, so;
        if (dklen > 32 || iters < 1) return -1;
        memset(k, 0, 64);
        if (pwlen > 64) { rusp_sha256_init(&s); rusp_sha256_update(&s, (const uint8_t *)pw, (size_t)pwlen); rusp_sha256_final(&s, hk); memcpy(k, hk, 32); }
        else memcpy(k, pw, (size_t)pwlen);
        for (int i = 0; i < 64; i++) { ip[i] = k[i] ^ 0x36; op[i] = k[i] ^ 0x5c; }
        rusp_sha256_init(&si); rusp_sha256_update(&si, ip, 64);
        rusp_sha256_init(&so); rusp_sha256_update(&so, op, 64);
        uint8_t one[4] = {0, 0, 0, 1};
        s = si; rusp_sha256_update(&s, (const uint8_t *)salt, (size_t)saltlen); rusp_sha256_update(&s, one, 4); rusp_sha256_final(&s, u);
        s = so; rusp_sha256_update(&s, u, 32); rusp_sha256_final(&s, u);
        memcpy(t, u, 32);
        for (intptr_t i = 1; i < iters; i++) {
          s = si; rusp_sha256_update(&s, u, 32); rusp_sha256_final(&s, u);
          s = so; rusp_sha256_update(&s, u, 32); rusp_sha256_final(&s, u);
          for (int j = 0; j < 32; j++) t[j] ^= u[j];
        }
        memcpy(out, t, (size_t)dklen);
        return dklen;
      }

      /* The same for an interpreter (rusp server on Fluxpinel), whose FFI
         passes no buffer to C: results come back as :binstr, and
         rusp_bc_res says what the call returned. */
      static _Thread_local char rusp_bc_out[64];
      static _Thread_local intptr_t rusp_bc_last;
      const char *rusp_bcrypt_bin(const char *pw, intptr_t pwlen, const char *setting) {
        rusp_bc_last = rusp_bcrypt(pw, pwlen, setting, rusp_bc_out);
        sp_ffi_bin_len = rusp_bc_last < 0 ? 0 : 60;
        return rusp_bc_out;
      }
      const char *rusp_pbkdf2_sha256_bin(const char *pw, intptr_t pwlen, const char *salt, intptr_t saltlen, intptr_t iters) {
        rusp_bc_last = rusp_pbkdf2_sha256(pw, pwlen, salt, saltlen, iters, rusp_bc_out, 32);
        sp_ffi_bin_len = rusp_bc_last < 0 ? 0 : 32;
        return rusp_bc_out;
      }
      intptr_t rusp_bc_res(void) { return rusp_bc_last; }

      /* ---- the CPU pool ------------------------------------------------------
         A bcrypt costs ~250 ms of CPU at cost 12. On the event loop it holds
         every connection of the worker for that long, so a request that
         runs on a coroutine hands it to a small pool of threads instead and
         parks; the thread wakes it through the coroutines' notify pipe
         (rusp_co_notify, lib/rusp/server/coroutine.rb). The threads touch
         no Ruby object: a job carries copies of its inputs and its output
         buffer. RUSP_CPU_THREADS sets the pool's size (default: half the
         cores, at least 1, at most 4); started at the first job, in the
         worker that needs it. */
      #include <pthread.h>
      intptr_t rusp_co_notify(intptr_t h);
      typedef struct rusp_bcj {
        char pw[73]; intptr_t pwlen; char setting[30]; char out[64];
        intptr_t res; intptr_t co; int done; int abandoned; struct rusp_bcj *next;
      } rusp_bcj;
      static pthread_mutex_t rusp_bcp_mu = PTHREAD_MUTEX_INITIALIZER;
      static pthread_cond_t rusp_bcp_cv = PTHREAD_COND_INITIALIZER;
      static rusp_bcj *rusp_bcp_qh, *rusp_bcp_qt;
      static int rusp_bcp_threads;
      static void *rusp_bcp_worker(void *arg) {
        (void)arg;
        for (;;) {
          pthread_mutex_lock(&rusp_bcp_mu);
          while (!rusp_bcp_qh) pthread_cond_wait(&rusp_bcp_cv, &rusp_bcp_mu);
          rusp_bcj *j = rusp_bcp_qh;
          rusp_bcp_qh = j->next;
          if (!rusp_bcp_qh) rusp_bcp_qt = NULL;
          pthread_mutex_unlock(&rusp_bcp_mu);
          j->res = rusp_bcrypt(j->pw, j->pwlen, j->setting, j->out);
          memset(j->pw, 0, sizeof j->pw);
          pthread_mutex_lock(&rusp_bcp_mu);
          j->done = 1;
          int gone = j->abandoned;
          pthread_mutex_unlock(&rusp_bcp_mu);
          if (gone) { memset(j, 0, sizeof *j); free(j); }
          else rusp_co_notify(j->co);
        }
        return NULL;
      }
      static int rusp_bcp_start(void) {
        if (rusp_bcp_threads > 0) return 1;
        intptr_t n = 0;
        const char *e = getenv("RUSP_CPU_THREADS");
        if (e && *e) n = atol(e);
        if (n <= 0) { intptr_t c = sysconf(_SC_NPROCESSORS_ONLN); n = c / 2; if (n < 1) n = 1; if (n > 4) n = 4; }
        for (intptr_t i = 0; i < n; i++) {
          pthread_t t;
          pthread_attr_t a;
          pthread_attr_init(&a);
          pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
          pthread_attr_setstacksize(&a, 256 * 1024);
          if (pthread_create(&t, &a, rusp_bcp_worker, NULL) == 0) rusp_bcp_threads++;
          pthread_attr_destroy(&a);
        }
        return rusp_bcp_threads > 0;
      }
      /* A job for coroutine co: its id, 0 when the pool cannot take it
         (the caller then hashes inline). */
      intptr_t rusp_bc_submit(const char *pw, intptr_t pwlen, const char *setting, intptr_t co) {
        if (strlen(setting) >= sizeof(((rusp_bcj *)0)->setting)) return 0;
        if (!rusp_bcp_start()) return 0;
        rusp_bcj *j = (rusp_bcj *)calloc(1, sizeof *j);
        if (!j) return 0;
        intptr_t n = pwlen > 72 ? 72 : pwlen;
        memcpy(j->pw, pw, (size_t)n); j->pwlen = n;
        strcpy(j->setting, setting);
        j->co = co;
        pthread_mutex_lock(&rusp_bcp_mu);
        if (rusp_bcp_qt) rusp_bcp_qt->next = j; else rusp_bcp_qh = j;
        rusp_bcp_qt = j;
        pthread_cond_signal(&rusp_bcp_cv);
        pthread_mutex_unlock(&rusp_bcp_mu);
        return (intptr_t)(intptr_t)j;
      }
      intptr_t rusp_bc_done(intptr_t id) {
        rusp_bcj *j = (rusp_bcj *)(intptr_t)id;
        pthread_mutex_lock(&rusp_bcp_mu);
        int d = j->done;
        pthread_mutex_unlock(&rusp_bcp_mu);
        return d;
      }
      /* The result into out (60 bytes), the job freed: bcrypt's answer. */
      intptr_t rusp_bc_take(intptr_t id, void *out) {
        rusp_bcj *j = (rusp_bcj *)(intptr_t)id;
        intptr_t r = j->res;
        if (r > 0) memcpy(out, j->out, 60);
        memset(j, 0, sizeof *j);
        free(j);
        return r;
      }
      /* The waiter went away (cancelled): the thread frees the job. */
      intptr_t rusp_bc_abandon(intptr_t id) {
        rusp_bcj *j = (rusp_bcj *)(intptr_t)id;
        pthread_mutex_lock(&rusp_bcp_mu);
        int d = j->done;
        j->abandoned = 1;
        pthread_mutex_unlock(&rusp_bcp_mu);
        if (d) { memset(j, 0, sizeof *j); free(j); }
        return 1;
      }
    C

    ffi_func :rusp_bcrypt, [:str, :long, :str, :ptr], :long
    ffi_func :rusp_pbkdf2_sha256, [:str, :long, :str, :long, :long, :ptr, :long], :long
    ffi_func :rusp_bcrypt_bin, [:str, :long, :str], :binstr
    ffi_func :rusp_pbkdf2_sha256_bin, [:str, :long, :str, :long, :long], :binstr
    ffi_func :rusp_bc_res, [], :long
    ffi_func :rusp_bc_submit, [:str, :long, :str, :long], :long
    ffi_func :rusp_bc_done, [:long], :long
    ffi_func :rusp_bc_take, [:long, :ptr], :long
    ffi_func :rusp_bc_abandon, [:long], :long

    ALPHABET = "./ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"

    # The cost of new hashes: RUSP_BCRYPT_COST, default 12.
    #: () -> Integer
    def self.default_cost
      c = ENV["RUSP_BCRYPT_COST"].to_i
      c = 12 if c == 0
      c = 4 if c < 4
      c = 31 if c > 31
      c
    end

    # 16 random bytes in bcrypt's base64: the 22-character salt.
    #: () -> String
    def self.gen_salt
      bytes = SecureRandom.random_bytes(16).b
      out = +""
      i = 0
      while i < 16
        c1 = bytes.getbyte(i)
        i += 1
        out << ALPHABET[c1 >> 2]
        c1 = (c1 & 0x03) << 4
        if i >= 16
          out << ALPHABET[c1]
          break
        end
        c2 = bytes.getbyte(i)
        i += 1
        out << ALPHABET[c1 | (c2 >> 4)]
        c1 = (c2 & 0x0f) << 2
        c2 = bytes.getbyte(i)
        i += 1
        out << ALPHABET[c1 | (c2 >> 6)]
        out << ALPHABET[c2 & 0x3f]
      end
      out
    end

    # The full hash for `secret` under `setting` ("$2a$12$" + 22-char salt,
    # or a whole existing hash), or nil if the setting is malformed.
    #: (String, String) -> String?
    def self.hash_secret(secret, setting)
      if $rusp_bc_offload && !Native::INTERPRETED
        co = Co.current
        return BCrypt.hash_on_pool(secret, setting[0, 29].to_s, co) if co >= 0 && Co.rusp_co_can_park(co) == 1 && Rusp.co_watch_notify
      end
      if Native::INTERPRETED
        h = BCrypt.rusp_bcrypt_bin(secret, secret.bytesize, setting[0, 29].to_s)
        return nil if BCrypt.rusp_bc_res < 0
        return h.force_encoding(Encoding::UTF_8)
      end
      buf = IO::Buffer.new(64)
      n = BCrypt.rusp_bcrypt(secret, secret.bytesize, setting[0, 29].to_s, buf)
      return nil if n < 0
      buf.get_string(0, 60).force_encoding(Encoding::UTF_8)
    end

    # On the CPU pool, the calling coroutine parked meanwhile (the loop
    # serves its other connections).
    #: (String, String, Integer) -> String?
    def self.hash_on_pool(secret, setting, co)
      id = BCrypt.rusp_bc_submit(secret, secret.bytesize, setting, co)
      if id == 0
        buf = IO::Buffer.new(64)
        n = BCrypt.rusp_bcrypt(secret, secret.bytesize, setting, buf)
        return n < 0 ? nil : buf.get_string(0, 60).force_encoding(Encoding::UTF_8)
      end
      taken = false
      begin
        Co.wait(-1) while BCrypt.rusp_bc_done(id) == 0
        buf = IO::Buffer.new(64)
        n = BCrypt.rusp_bc_take(id, buf)
        taken = true
        n < 0 ? nil : buf.get_string(0, 60).force_encoding(Encoding::UTF_8)
      ensure
        BCrypt.rusp_bc_abandon(id) unless taken
      end
    end

    # A new hash: "$2a$12$...". Only the first 72 bytes of a password count.
    #: (String, ?cost: Integer) -> String
    def self.create(secret, cost: BCrypt.default_cost)
      c = cost < 4 ? 4 : (cost > 31 ? 31 : cost)
      setting = "$2a$" + (c < 10 ? "0" : "") + c.to_s + "$" + BCrypt.gen_salt
      BCrypt.hash_secret(secret, setting).to_s
    end

    #: (String) -> bool
    def self.valid_hash?(h)
      h.match?(/\A\$2[aby]\$\d\d\$[.\/A-Za-z0-9]{53}\z/)
    end

    # The cost a hash was made with (0 if it is not a bcrypt hash).
    #: (String) -> Integer
    def self.cost(h)
      BCrypt.valid_hash?(h) ? h[4, 2].to_s.to_i : 0
    end

    # Constant-time check of `secret` against a stored bcrypt hash.
    #: (String, String) -> bool
    def self.verify(secret, digest)
      return false unless BCrypt.valid_hash?(digest)
      got = BCrypt.hash_secret(secret, digest)
      !got.nil? && Rusp.secure_compare(got, digest)
    end

    # PBKDF2-HMAC-SHA256 (hex), for Rusp's older "pbkdf2$<iter>$<salt>$<hex>" digests.
    #: (String, String, Integer) -> String
    def self.pbkdf2_hex(secret, salt, iterations)
      if Native::INTERPRETED
        dk = BCrypt.rusp_pbkdf2_sha256_bin(secret, secret.bytesize, salt, salt.bytesize, iterations)
        return "" if BCrypt.rusp_bc_res < 0
        return dk.unpack1("H*").to_s
      end
      buf = IO::Buffer.new(32)
      n = BCrypt.rusp_pbkdf2_sha256(secret, secret.bytesize, salt, salt.bytesize, iterations, buf, 32)
      return "" if n < 0
      buf.get_string(0, 32).unpack1("H*").to_s
    end
  end

  module BCrypt
    # True when `plain` matches a stored digest: bcrypt ("$2…"), or Rusp's
    # older "pbkdf2$<iter>$<salt>$<hex>". Both password paths (include
    # Rusp::SecurePassword and has_secure_password) verify through this.
    #: (String, String) -> bool
    def self.verify_digest(plain, digest)
      return BCrypt.dummy_verify(plain) if digest.empty?
      return BCrypt.verify(plain, digest) if digest.start_with?("$2")
      parts = digest.split("$")
      return false unless parts.size == 4 && parts[0] == "pbkdf2"
      dk = BCrypt.pbkdf2_hex(plain, parts[2].to_s, parts[1].to_s.to_i)
      Rusp.secure_compare(dk, parts[3].to_s)
    end
  end

  module BCrypt
    # Spends the time a real check would (a bcrypt at the default cost) and
    # answers false: a login form for an unknown account then takes as
    # long as one with a wrong password, so timing does not tell which
    # emails have accounts (authenticate_by does the same).
    #   user = User.find_by(email: e)
    #   ok = user ? user.authenticate(pw) : Rusp::BCrypt.dummy_verify(pw)
    #: (String) -> bool
    def self.dummy_verify(plain)
      d = $rusp_bcrypt_dummy
      if d.empty?
        d = BCrypt.create("rusp-dummy-" + SecureRandom.hex(8))
        $rusp_bcrypt_dummy = d
      end
      BCrypt.verify(plain, d)
      false
    end
  end
  $rusp_bcrypt_dummy = ""
  # RUSP_CPU_OFFLOAD=0: bcrypt runs on the event loop even in a request
  # that could park.
  $rusp_bc_offload = ENV["RUSP_CPU_OFFLOAD"] != "0"

  # has_secure_password, bcrypt edition (see the top of this file). These
  # definitions replace the PBKDF2-only ones in rusp/record.
  module SecurePassword
    def password=(plain)
      @password_plain = plain.to_s
      return if plain.nil? || plain.to_s.empty?
      write_attribute("password_digest", Rusp::BCrypt.create(plain.to_s))
    end

    def authenticate(plain)
      Rusp::BCrypt.verify_digest(plain.to_s, read_attribute("password_digest").to_s) ? self : false
    end

    # True when the stored digest is not bcrypt at the current cost (an
    # app can then re-save `password = plain` after a successful login).
    def password_digest_outdated?
      d = read_attribute("password_digest").to_s
      Rusp::BCrypt.cost(d) != Rusp::BCrypt.default_cost
    end
  end
end

# The bcrypt gem's names that an app's code and test fixtures call
# (`<%= BCrypt::Password.create("password") %>` in test/fixtures/users.yml,
# as the authentication generator writes it), over Rusp::BCrypt. A
# password is its digest, a String.
module BCrypt
  module Password
    #: (String, ?cost: Integer?) -> String
    def self.create(secret, cost: nil)
      Rusp::BCrypt.create(secret.to_s, cost: cost.nil? ? Rusp::BCrypt.default_cost : cost.to_i)
    end
  end

  module Engine
    MIN_COST = 4
    MAX_COST = 31

    # The cost new digests get (RUSP_BCRYPT_COST; the minimum, 4, in rusp test).
    def self.cost
      Rusp::BCrypt.default_cost
    end
  end
end
