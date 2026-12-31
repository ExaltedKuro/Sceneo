# Sceneo development dependencies

The Xcode app links the dynamic [AMSMB2 4.0.3](https://github.com/amosavian/AMSMB2/tree/4.0.3) product. The wrapper is MIT licensed and incorporates [libsmb2](https://github.com/sahlberg/libsmb2) under LGPL 2.1. See the [upstream licensing notes](https://github.com/amosavian/AMSMB2/tree/4.0.3#license) and [wrapper license](https://github.com/amosavian/AMSMB2/blob/4.0.3/LICENSE). Keep the dynamic product separate. Before binary distribution, review notices, library source availability, relinking and signing obligations. The upstream package also declares swift-atomics for its own tests.

CI uses [go-smb v1.1.0](https://github.com/PlakarKorp/go-smb/tree/v1.1.0) as a separate loopback test server. The server, Go toolchain, Node, OpenSSL and fixture credentials are not bundled into the app.
