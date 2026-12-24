# BLE discovery and Wi-Fi streaming

SideScreen uses Bluetooth Low Energy only to refresh the Wi-Fi endpoint of a
previously paired Mac. Video, input, control, and statistics continue to use the
existing Wi-Fi TCP/UDP transport.

## Connection sequence

1. The first connection still scans the Mac QR code. This provisions a random
   32-byte pairing token to both devices.
2. While the Mac wireless server is running, it advertises only the SideScreen
   BLE service UUID. The advertisement contains no IP address, device name,
   port, or stable identifier.
3. When the user taps **Reconnect**, Android connects to the saved address right
   away. At the same time it scans for that service and reads its endpoint
   characteristic.
4. Android verifies the characteristic with the saved QR token. A valid result
   replaces the cached host. The saved display port is preserved because the
   advertisement describes the first wireless display, which may be different
   from the tablet's paired display. If that display's port changes, scan its
   QR code again.
5. Android opens the normal authenticated TCP connection. Video negotiates the
   existing UDP path, with TCP as its compatibility fallback.
6. Bluetooth only matters when the Mac has moved: a verified address that
   differs from the saved one replaces the attempt in progress. A failure of the
   saved address is reported once discovery has also finished (three seconds at
   most), or at once when Bluetooth is unavailable or permission is declined.

## Automatic reconnect (Android)

A wireless stream that ends without the user disconnecting reconnects on its
own for up to 60 seconds, with a **Stop** button. Retries back off from 0.3 to
5 seconds; Wi-Fi becoming available triggers one immediately, and Bluetooth is
consulted from the second retry on, at most every 10 seconds. A link that stays
silent for about 5 seconds (20 unanswered pings) counts as lost.

Reconnecting stops when the Mac rejects the token, and when the Mac closes an
automatically reconnected stream within 15 seconds: two devices paired to the
same display would otherwise keep evicting each other.

BLE discovery does not make unrelated Wi-Fi networks routable. Both devices
must still have an IP path between them. Its purpose is to handle DHCP address
changes and remove repeat QR scans on the same reachable network.

## GATT identifiers

| Item | UUID |
| --- | --- |
| Discovery service | `7A1E0001-6B2C-4D91-A1F0-5D0E531D5001` |
| Endpoint characteristic | `7A1E0002-6B2C-4D91-A1F0-5D0E531D5001` |

The endpoint characteristic is read-only.

## Endpoint payload

All integers use network byte order.

| Offset | Size | Field |
| ---: | ---: | --- |
| 0 | 4 | ASCII magic `SSB1` |
| 4 | 1 | Protocol version, currently `1` |
| 5 | 4 | `floor(unixTime / 30)`, unsigned |
| 9 | 2 | Main TCP stream port |
| 11 | 4 | IPv4 address |
| 15 | 16 | First 16 bytes of `HMAC-SHA256(token, bytes[0..<15])` |

Total size: 31 bytes. The receiver accepts the current 30-second slot plus one
adjacent slot for clock and boundary tolerance. The HMAC binds the complete
endpoint and freshness value to the high-entropy QR token without transmitting
that token over Bluetooth.

Golden test vector:

```text
token:   000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
time:    1700000000
host:    192.168.4.2
port:    54321
payload: 53534231010360aa2ad431c0a80402ae6471bf396ef678056bf83b81836ccb
```

## Security properties

- Passive BLE observers learn only that a SideScreen host is nearby.
- An unpaired scanner may read the 31-byte value but cannot validate it or
  alter the endpoint without the token.
- Replayed endpoint values expire in roughly 30–60 seconds.
- The normal wireless handshake still authenticates the stream connection, so
  BLE discovery is never the sole authorization check.
- The current Wi-Fi video transport is authenticated but not encrypted. Adding
  per-session key derivation and AEAD for UDP is a separate follow-up.

## Scope and next step

This implementation solves discovery, not direct Wi-Fi creation. A future
router-free mode can use Android `LocalOnlyHotspot`, deliver its temporary SSID
and password through an authenticated BLE exchange, and have macOS join it via
CoreWLAN. The endpoint proof and existing stream handshake can remain unchanged.
