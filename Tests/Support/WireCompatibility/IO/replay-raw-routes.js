// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

"use strict";

// Offline CoatyJS oracle for mixedIoRoutes. Only the local point lookup and
// transport are fixtures. The pinned manager owns association and dispatch.
const assert = require("assert").strict;
const { CommunicationManager } = require("@coaty/core");
assert.equal(require("@coaty/core/package.json").version, "2.4.0");
const source = "33333333-3333-4333-8333-333333333333";
const profile = `coaty/3/mixed/IOV/${source}`;
const external = "external/a";
const actors = [
    { objectId: "11111111-1111-4111-8111-111111111111", useRawIoValues: true },
    { objectId: "22222222-2222-4222-8222-222222222222", useRawIoValues: true },
];
const subscriptions = [];
const manager = Object.assign(Object.create(CommunicationManager.prototype), {
    _ioActorItems: new Map(),
    _observedIoValueItems: new Map(),
    _observedIoStateItems: new Map(),
    _findIoPointById: id => actors.find(actor => actor.objectId === id),
    _binding: { subscribe: request => subscriptions.push(request) },
});
const deliveries = [];
const observers = actors.map(actor => manager.observeIoValue(actor).subscribe(bytes => {
    deliveries.push([actor.objectId, Buffer.from(bytes)]);
}));
function associate(ioActorId, associatingRoute, isExternalRoute) {
    manager._handleAssociate({ data: { ioSourceId: source, ioActorId, associatingRoute, isExternalRoute } });
}
associate("44444444-4444-4444-8444-444444444444", "external/b", true);
associate(actors[0].objectId, profile, false);
associate(actors[1].objectId, external, true);
assert.deepEqual(subscriptions.map(s => [s.eventTypeFilter, s.isDataRaw]), [[profile, true], [external, true]]);
for (const prefix of Buffer.from('"-0123456789[fnt{')) {
    const data = Buffer.from([prefix, 0, 255]);
    for (const correlationId of [profile, external, "external/b", "external/unmatched"]) {
        manager._dispatchIoValue({ correlationId, data });
    }
    assert.deepEqual(deliveries.splice(0), actors.map(actor => [actor.objectId, data]));
}
observers.forEach(observer => observer.unsubscribe());
console.log("CoatyJS 2.4.0 delivered all 17 raw prefixes to each matching actor only.");
