# Documentation

Everything except the top-level [`README.md`](../README.md) lives here. Diagrams are in
[`images/`](images/): the PNGs that the documents embed, next to their editable `.drawio` sources.

## Documents

| Document | What it covers |
|---|---|
| [`INSTALL.md`](INSTALL.md) | The stand-alone installer: one template and a pipeline deploy everything except the Raspberry Pi, with no GitHub at deploy time. How to check and change the WiFi and broker settings. |
| [`DEPLOYMENT.md`](DEPLOYMENT.md) | The deployment guide: deploy, build the firmware, provision the Builder-Pi and the WiFi AP, flash the first device, update and tear down. Follows the Workshop Studio operator chapter. |
| [`broker-container.md`](broker-container.md) | The containerized PQC Mosquitto broker (ECS Fargate, NLB, Private CAs). |
| [`raw-device-builder.md`](raw-device-builder.md) | The device build and registration pipeline and the Builder-Pi. |
| [`dashboard.md`](dashboard.md) | The dashboard backend and frontend. |
| [`lambda-functions.md`](lambda-functions.md) | The extracted Lambda function code. |
| [`esp32-flash.md`](esp32-flash.md) | The legacy manual flashing path (not the workshop flow). |
| [`attendee-serial-monitor.md`](attendee-serial-monitor.md) | How an attendee reads a device's serial output on macOS and Windows. |
| [`standalone-iot-core-setup.md`](standalone-iot-core-setup.md) | The standalone single-device `iot-core-setup.yaml` template (not the workshop deployment). |

## Diagrams (`images/`)

| What it shows | Files in `images/` | Used in |
|---|---|---|
| Architecture: every component, and where each one sits | `architecture.png`, `architecture.drawio` | README |
| Deployment pipeline: registration, then OTA migration | `deployment-pipeline.png`, `.drawio` | README |
| What deploying the project does, end to end | `deployment-flow.png`, `.drawio` | README, DEPLOYMENT.md |
| Registration (one Lambda, no firmware build) | `registration-flow.png`, `.drawio` | README, DEPLOYMENT.md |
| Firmware build (five versions, built and signed once) | `firmware-build-flow.png`, `.drawio` | README, DEPLOYMENT.md |
| Broker build and start-up | `broker-build-flow.png`, `.drawio` | README, DEPLOYMENT.md |
| Broker network path: where PQC is and is not used | `broker-network-flow.png`, `.drawio` | README, DEPLOYMENT.md |
| OTA migration | `ota-migration-flow.png`, `.drawio` | README, DEPLOYMENT.md |
| Device data path (simple) | `broker-path.png` | README |

## Files that stay where they are

`LICENSE`, `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md` and `SECURITY_FINDINGS.md` stay at the repository root, where GitHub
and the secret scanner expect them.
