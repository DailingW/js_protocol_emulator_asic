"""Transport-independent host loader for generated demo images.

`transfer(frame)` must send a complete MSB-first, mode-0 host SPI frame under
one assertion of CS_N and return the bytes received simultaneously. Reset,
clock, protocol pad wiring, and the optional ARM pin are board-specific.
"""
import argparse
import json
from pathlib import Path
import time


class Host:
    def __init__(self, transfer, timeout=2.0):
        self.transfer = transfer
        self.timeout = timeout

    def frame(self, data):
        received = bytes(self.transfer(list(data)))
        if len(received) != len(data):
            raise IOError('SPI transfer returned the wrong number of bytes')
        return received

    def read_local(self, address):
        return self.frame([address, 0])[1]

    def wait(self, predicate, description):
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            if predicate():
                return
        raise TimeoutError(description)

    def read_core(self, address):
        self.frame([0x86, address])
        self.wait(lambda: self.read_local(0x03) & 0x10, 'core read mailbox')
        return self.read_local(0x07)

    def program(self, image):
        if self.read_core(0x00) != 0:
            raise RuntimeError('reset the ASIC before programming a one-shot demo')
        for frame in image['host_setup_frames']:
            self.wait(lambda: self.read_local(0x71) >= len(frame)-1, 'command FIFO free')
            self.frame(frame)
        if image['initial_payload_frame']:
            self.write_payload(bytes(image['initial_payload_frame'][1:]))
        # The ordered read completes after all prior config writes.
        if self.read_core(0x72) & 8 or self.read_local(0x03) & 0xa0:
            raise RuntimeError('ASIC rejected a configuration command or payload')

    def start(self, image):
        self.frame(image['run_frame'])
        if self.read_core(0x00) != image['run_frame'][1]:
            raise RuntimeError('ASIC did not accept RUN_CONTROL')

    def write_payload(self, payload):
        """FIFO-flow-controlled write; also returns concurrent RX bytes.

        When RX is empty the ASIC returns zeros and marks RX underrun, as
        specified by the current full-duplex STREAM_CMD ABI.
        """
        result = bytearray()
        offset = 0
        while offset < len(payload):
            chunk_size = min(8, len(payload)-offset)
            self.wait(lambda: self.read_local(0x04) >= 8*min(4,chunk_size), 'TX FIFO free')
            count = min(chunk_size, self.read_local(0x04)//8)
            result.extend(self.frame([0xff, *payload[offset:offset+count]])[1:])
            offset += count
        return bytes(result)

    def read_payload(self, byte_count):
        """Drain RX, sending dummy MOSI bytes. A TX sink is needed for long RX-only bursts."""
        result = bytearray()
        while len(result) < byte_count:
            self.wait(lambda: self.read_local(0x05) >= 8 and self.read_local(0x04) >= 8,
                      'RX data and dummy TX space')
            count = min(byte_count-len(result), self.read_local(0x05)//8, self.read_local(0x04)//8)
            if count:
                result.extend(self.frame([0xff]+[0]*count)[1:])
        return bytes(result)


def main():
    parser = argparse.ArgumentParser(description='Load a demo on a Linux spidev adapter (reset and wiring must already be ready).')
    parser.add_argument('image', type=Path)
    parser.add_argument('--bus', type=int, required=True)
    parser.add_argument('--device', type=int, required=True)
    parser.add_argument('--speed', type=int, default=1_000_000)
    parser.add_argument('--run', action='store_true', help='Also enable the programmed RX/TX engines')
    args = parser.parse_args()
    import spidev  # optional, only required for a real Linux SPI adapter
    image = json.loads(args.image.read_text())
    spi = spidev.SpiDev()
    spi.open(args.bus, args.device)
    spi.mode = 0
    spi.max_speed_hz = args.speed
    try:
        host = Host(spi.xfer2)
        host.program(image)
        if args.run:
            host.start(image)
        print(f"Loaded {image['name']}; run={args.run}; ARM={image['trigger_pin']}")
        if image['remaining_payload_bytes']:
            print(f"{len(image['remaining_payload_bytes'])} additional payload bytes require refill during execution; use Host.write_payload from your board driver.")
    finally:
        spi.close()


if __name__ == '__main__':
    main()
