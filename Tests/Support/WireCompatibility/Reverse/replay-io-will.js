// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
"use strict";

// Replay the frames checked by AxolotyRuntimeIoTests through Mosquitto.
// MQTT.js plays the captured publisher. CoatyJS decodes the broker's events.
const assert = require("node:assert").strict;
const { once } = require("node:events");
const { ChannelEvent, Container } = require("@coaty/core");
const mqtt = require("mqtt");
const { advertisements, will } = require("./axoloty-io-lifecycle.json");
const brokerUrl = process.env.BROKER_URL;
const objects = advertisements.map(frame => JSON.parse(frame.payload).object);
const ids = objects.map(object => object.objectId);
const observer = Container.resolve({}, {
    common: { agentIdentity: { name: "coatyjs-io-will-observer" } },
    communication: { namespace: "host-io-wire", shouldAutoStart: false }
});
const manager = observer.communicationManager;
const active = new Set();
const timeout = setTimeout(() => {
    console.error("Timed out replaying IO lifecycle", [...active]);
    process.exit(1);
}, 15000);

async function run() {
    await manager.start({ brokerUrl });
    let ready;
    const subscribed = new Promise(resolve => { ready = resolve; });
    let joined;
    let departed;
    for (const object of objects) {
        manager.observeAdvertiseWithCoreType(object.coreType).subscribe(event => {
            if (event.data.object.objectId !== object.objectId) return;
            assert.equal(event.sourceId, ids[0]);
            active.add(object.objectId);
            if (active.size === ids.length) joined();
        });
    }
    manager.observeDeadvertise().subscribe(event => {
        if (event.sourceId !== ids[0]) return;
        assert.deepEqual(event.data.objectIds, ids);
        for (const id of event.data.objectIds) active.delete(id);
        assert.equal(active.size, 0);
        departed();
    });
    // A channel round trip on the same connection confirms the subscriptions.
    const channel = "io-will-ready";
    manager.observeChannel(channel).subscribe(() => ready());
    manager.publishChannel(ChannelEvent.withObject(channel, objects[0]));
    await subscribed;
    for (const phase of ["startup", "restart"]) {
        const allAdvertised = new Promise(resolve => { joined = resolve; });
        const publisher = mqtt.connect(brokerUrl, { reconnectPeriod: 0, will });
        await once(publisher, "connect");
        for (const { topic, payload } of advertisements) publisher.publish(topic, payload);
        await allAdvertised;
        console.log(JSON.stringify({ phase, active: [...active] }));
        if (phase === "startup") {
            const removed = new Promise(resolve => { departed = resolve; });
            publisher.stream.destroy(); // No MQTT DISCONNECT. Only the broker sends DAD.
            await removed;
            console.log(JSON.stringify({ phase: "will", active: [...active] }));
        } else {
            publisher.end();
        }
    }
    observer.shutdown();
    clearTimeout(timeout);
}

run().catch(error => {
    console.error(error);
    process.exit(1);
});
