# network, wi-fi and ssh

guest traffic follows `utun → brighton_netd → SLIP/UART → BrightonNetworkLink → BrightonNet`. the host runs tcp through lwip, forwards udp and answers dns through ordinary host sockets. the guest is at `10.0.2.15`, the gateway at `10.0.2.2`, and dns at `10.0.2.3`. [guest daemon](../../ios-tools/brighton_netd), [swift link](../../engine/session/BrightonNetworkLink.swift), [c interface](../../core/net/include/brighton_net.h)

## where to look when the network fails

- if ios shows no connection, check the guest interface and its wi-fi adapter. `BrightonWiFiBridge` carries commands and replies. `BrightonHostNetwork` keeps the virtual network state.
- if the interface is up, check routes and packet counts. dns goes through `core/net/dns.c`.
- `brighton_session_forward` listens on a host tcp port and forwards connections to a guest port. it binds to loopback by default. pass 0 to let the host pick a port and read it from `bound_port`. if the port opens but ssh fails, check the guest server and credentials.

[ios network setup](../guest/ios.md#network), [wi-fi](../guest/ios.md#wi-fi), [network tests](../../tests/net_test.c)
