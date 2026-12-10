# Your device: a Pico W in MicroPython 1.23 or later. It sends its temperature
# to your app every 10 seconds and does what the app answers: the starter app
# turns the on-board LED on above 25 C. `make flash` puts this file, secrets.py
# and the Deevnet Root CA on the board.
import json
import machine
import network
import ssl
import time

from umqtt.simple import MQTTClient

from secrets import BROKER, DEVICE, PASS, PSK, SSID, TENANT, USER

led = machine.Pin("LED", machine.Pin.OUT)

wlan = network.WLAN(network.STA_IF)
wlan.active(True)
wlan.connect(SSID, PSK)
while not wlan.isconnected():
    time.sleep(0.5)

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
ctx.verify_mode = ssl.CERT_REQUIRED
ctx.load_verify_locations(cadata=open("deevnet-root-ca.der", "rb").read())


def on_command(topic, msg):
    command = json.loads(msg)
    print("command:", command)
    if "led" in command:
        led.value(command["led"] == "on")


c = MQTTClient(f"{TENANT}-{DEVICE}", BROKER, port=8883, user=USER, password=PASS,
               keepalive=60, ssl=ctx)
c.set_callback(on_command)
c.connect()
c.subscribe(f"{TENANT}/sensors/{DEVICE}/command")
c.publish(f"{TENANT}/log/{DEVICE}", json.dumps({"level": "info", "msg": "boot ok"}))

sensor = machine.ADC(4)                        # the RP2040's on-chip temperature sensor
while True:
    volts = sensor.read_u16() * 3.3 / 65535
    temp_c = 27 - (volts - 0.706) / 0.001721
    c.publish(f"{TENANT}/sensors/{DEVICE}/telemetry", json.dumps({"temp_c": round(temp_c, 1)}))
    c.check_msg()                              # deliver any command that arrived
    time.sleep(10)
