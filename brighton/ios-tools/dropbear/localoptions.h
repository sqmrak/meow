/* ios 6 has no setresgid, which privilege dropping and unix socket forwarding need */
#define DROPBEAR_SVR_DROP_PRIVS 0
#define DROPBEAR_SVR_LOCALSTREAMFWD 0
#define DROPBEAR_SVR_REMOTESTREAMFWD 0
/* the ios runs one daemon per boot, a re-exec per connection costs a dyld start in the emulator */
#define DROPBEAR_REEXEC 0
/* every client has curve25519 and ed25519, the post-quantum kex and security keys only add size */
#define DROPBEAR_SNTRUP761 0
#define DROPBEAR_MLKEM768 0
#define DROPBEAR_SK_KEYS 0
#define DROPBEAR_SVR_AGENTFWD 0
