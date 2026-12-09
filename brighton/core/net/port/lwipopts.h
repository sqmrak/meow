#ifndef BRIGHTON_LWIPOPTS_H
#define BRIGHTON_LWIPOPTS_H

/* the stack terminates the ios tcp on the host. one thread owns it
   (core/net/net.c), it never sees the host network, and its only interface
   is the serial link to the ios */

#define NO_SYS                          1
#define SYS_LIGHTWEIGHT_PROT            0
#define LWIP_NETCONN                    0
#define LWIP_SOCKET                     0
#define LWIP_NETIF_API                  0

/* static pools only, so a busy ios cannot grow the host heap */
#define MEM_LIBC_MALLOC                 0
#define MEMP_MEM_MALLOC                 0
#define MEM_USE_POOLS                   0
#define MEM_ALIGNMENT                   8

/* the ios is configured for ipv4 only */
#define LWIP_IPV4                       1
#define LWIP_IPV6                       0
#define LWIP_TCP                        1
#define LWIP_UDP                        1
#define LWIP_RAW                        0
#define LWIP_ICMP                       1

/* ios bytes cross an emulated uart, so every checksum is checked */
#define CHECKSUM_GEN_IP                 1
#define CHECKSUM_GEN_UDP                1
#define CHECKSUM_GEN_TCP                1
#define CHECKSUM_GEN_ICMP               1
#define CHECKSUM_CHECK_IP               1
#define CHECKSUM_CHECK_UDP              1
#define CHECKSUM_CHECK_TCP              1
#define CHECKSUM_CHECK_ICMP             1

/* a point to point link carrying bare ip */
#define LWIP_ARP                        0
#define LWIP_ETHERNET                   0
#define LWIP_DHCP                       0
#define LWIP_AUTOIP                     0
#define LWIP_ACD                        0
#define LWIP_IGMP                       0
#define PPP_SUPPORT                     0
#define LWIP_SNMP                       0
#define LWIP_ALTCP                      0
#define LWIP_DNS                        0
#define IP_FORWARD                      0
#define IP_REASSEMBLY                   1
#define IP_FRAG                         0

#define LWIP_NETIF_STATUS_CALLBACK      0
#define LWIP_NETIF_LINK_CALLBACK        0
#define LWIP_NETIF_HOSTNAME             0
#define LWIP_SO_RCVBUF                  0
#define LWIP_SINGLE_NETIF               1
#define LWIP_HAVE_LOOPIF                0
#define LWIP_NETIF_LOOPBACK             0
#define LWIP_NETIF_TX_SINGLE_PBUF       1

/* the link mtu is 1500, the same as the ios utun */
#define TCP_MSS                         1460
#define TCP_WND                         (44 * TCP_MSS)
#define TCP_SND_BUF                     (44 * TCP_MSS)
#define TCP_SND_QUEUELEN                ((4 * TCP_SND_BUF) / TCP_MSS)
#define TCP_QUEUE_OOSEQ                 1
#define LWIP_TCP_SACK_OUT               1

/* both ends of every connection are in this process, nothing can delay a
   duplicate for minutes. a short time-wait frees the capture slot sooner */
#define TCP_MSL                         2000UL

/* the capture table in core/net/capture.h holds up to 128 tcp flows, and
   core/net/net.c opens up to 16 more toward the ios for port forwards */
#define MEMP_NUM_TCP_PCB                144
#define MEMP_NUM_TCP_PCB_LISTEN         1
#define MEMP_NUM_UDP_PCB                1
#define MEMP_NUM_TCP_SEG                (4 * TCP_SND_QUEUELEN)
#define MEMP_NUM_REASSDATA              8
#define MEMP_NUM_SYS_TIMEOUT            8
#define MEM_SIZE                        (4 * 1024 * 1024)
#define PBUF_POOL_SIZE                  512
#define PBUF_POOL_BUFSIZE               1536
#define IP_REASS_MAX_PBUFS              64

#define LWIP_STATS                      0
#define LWIP_STATS_DISPLAY              0
#define LWIP_DEBUG                      0

#endif
