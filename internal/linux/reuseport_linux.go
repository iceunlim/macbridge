package linux

// Linux 的 SO_REUSEPORT。和系统 mDNS 进程同时绑定 5353 时需要它。
const soReusePort = 0x0f
