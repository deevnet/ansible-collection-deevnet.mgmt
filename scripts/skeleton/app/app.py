"""Your app: the service your devices hand their heavier work to.

It reads every setting from its environment (kit.env), so the same image runs on
your tenant's backend workload, on your computer, and later on a backend of your
own. This starter listens to every device's telemetry and answers each reading
with a command. Put your own logic in handle().
"""
import json
import logging
import os
import socket
import ssl

import paho.mqtt.client as mqtt

TENANT = os.environ["DEEVNET_TENANT"]
HOST = os.environ["MQTT_HOST"]
PORT = int(os.environ.get("MQTT_PORT", "8883"))
USER = os.environ["MQTT_USERNAME"]
PASSWORD = os.environ["MQTT_PASSWORD"]
CA_FILE = os.environ["MQTT_CA_FILE"]

# Topics carry your tenant's name first; the broker grants this app
# sensors/+/telemetry to read and sensors/+/command to write.
TELEMETRY = f"{TENANT}/sensors/+/telemetry"

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("app")


def handle(device, reading):
    """Your logic. Returns a command for the device, or None for no answer."""
    temp = reading.get("temp_c")
    if temp is None:
        return None
    return {"led": "on" if temp > 25 else "off"}


def on_connect(client, userdata, flags, reason, properties):
    if reason.is_failure:
        log.error("broker refused the connection: %s", reason)
        return
    log.info("connected to %s as %s", HOST, USER)
    client.subscribe(TELEMETRY)


def on_message(client, userdata, msg):
    device = msg.topic.split("/")[2]
    try:
        reading = json.loads(msg.payload)
    except ValueError:
        log.warning("%s: not JSON: %r", device, msg.payload[:80])
        return
    command = handle(device, reading)
    log.info("%s: %s -> %s", device, reading, command)
    if command is not None:
        client.publish(f"{TENANT}/sensors/{device}/command", json.dumps(command))


# A client id the broker sees once: another copy of this app (on your computer,
# say) would otherwise push this one off.
client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=f"{USER}-{socket.gethostname()}")
client.username_pw_set(USER, PASSWORD)
client.tls_set(ca_certs=CA_FILE, cert_reqs=ssl.CERT_REQUIRED)
client.on_connect = on_connect
client.on_message = on_message
client.connect(HOST, PORT, keepalive=60)
client.loop_forever()
