# Blynk Modbus gateway - installer

Installs the Blynk Modbus gateway on a Linux gateway, so Modbus RTU (RS485)
devices can be connected to [Blynk](https://blynk.io) and configured from
the Blynk dashboard - no code per device.

First add the **Modbus Gateway** Blueprint to your Blynk account and note
its template ID (Blynk Console: Developer Zone → My Templates → Modbus
Gateway → Info, `TMPLxxxxxxxx`). Then, on the gateway:

```sh
curl -fsSL https://raw.githubusercontent.com/Blynk-Technologies/modbus-gateway-install/main/install.sh | sudo BLYNK_TEMPLATE_ID=TMPLxxxxxxxx bash
```

It installs Docker if it's missing, asks which serial port the RS485 bus is
on, downloads the gateway image from this repo's latest release and starts
it. Then pair it from the Blynk app (Add device): it joins that template.

Running it again updates the gateway and keeps its pairing, config and
template ID (no need to give it again).

Without `BLYNK_TEMPLATE_ID` the gateway pairs as a dynamic device and the
Blynk app asks which template to use (Android app, developer accounts).

## Supported

- **Robustel EG series** (RobustOS Pro, e.g. EG5120, EG5100): the RS485 ports
  (COM1, COM2) and Bluetooth are set up automatically.
- **Other Debian/Ubuntu gateways** (64-bit or 32-bit ARM): the script asks for the RS485
  port, or set it, e.g. `sudo PORTS=/dev/ttyUSB0 bash`.

Bluetooth is needed for pairing from the Blynk app.

## Options

Environment variables, e.g. `curl ... | sudo RELEASE=2026-11-26 bash`:

| Variable | Meaning |
|---|---|
| `PORTS` | RS485 ports in order, e.g. `/dev/ttyUSB0` (RobustOS: `1,2`) |
| `RELEASE` | install a specific release instead of the latest |
| `BLYNK_TEMPLATE_ID` | the template to pair into; kept on later runs, `none` = pick it in the app |
| `HEALTH_SECONDS` | gateway health reporting interval, 0 = off (default 300) |

The full list is at the top of `install.sh`.

This repo holds only the installer and released images; the gateway's
source is developed in a private Blynk repo (pilot).
