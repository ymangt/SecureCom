import { AccessToken, RoomServiceClient, TrackSource } from 'livekit-server-sdk';

async function outcome(operation) {
    try {
        await operation();
        return 'confirmed';
    } catch (error) {
        return error?.code === 'not_found' ? 'absent' : 'failed';
    }
}

export function createMedia({ url, apiKey, apiSecret, cloud = false, roomService }) {
    const adminURL = url.replace(/^ws:/, 'http:').replace(/^wss:/, 'https:');
    const rooms = roomService ?? new RoomServiceClient(adminURL, apiKey, apiSecret, { requestTimeout: 5 });
    const roomName = callID => `securecom-${callID}`;
    return {
        async open(callID) {
            await rooms.createRoom({ name: roomName(callID), maxParticipants: 2, emptyTimeout: 90 });
        },
        async issue(callID, identity) {
            const access = new AccessToken(apiKey, apiSecret, { identity, ttl: '60s' });
            access.addGrant({
                room: roomName(callID), roomJoin: true, canSubscribe: true,
                canPublish: true, canPublishSources: [TrackSource.MICROPHONE], canPublishData: false,
            });
            return { url, token: await access.toJwt() };
        },
        async end(callID, identities, report) {
            const room = roomName(callID);
            let removals = [];
            if (cloud) {
                // A cutoff just after the current second also rejects tokens issued this second.
                const cutoff = BigInt(Math.floor(Date.now() / 1000) + 1);
                removals = await Promise.all(identities.map(async (identity, index) => {
                    report?.('remove', 'started', index);
                    const result = await outcome(() => rooms.removeParticipant(room, identity, { revokeTokenTs: cutoff }));
                    report?.('remove', result, index);
                    return result;
                }));
            }
            // A failed removal must never prevent deletion of the room.
            report?.('delete', 'started');
            const result = await outcome(() => rooms.deleteRoom(room));
            report?.('delete', result);
            return { removals, room: result };
        },
    };
}
