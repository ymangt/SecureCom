import { AccessToken, RoomServiceClient, TrackSource } from 'livekit-server-sdk';

export function createMedia({ url, apiKey, apiSecret, cloud = false }) {
    const adminURL = url.replace(/^ws:/, 'http:').replace(/^wss:/, 'https:');
    const rooms = new RoomServiceClient(adminURL, apiKey, apiSecret, { requestTimeout: 5 });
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
        async end(callID, identities) {
            const room = roomName(callID);
            if (cloud) {
                // A cutoff just after the current second also rejects tokens issued this second.
                const cutoff = BigInt(Math.floor(Date.now() / 1000) + 1);
                await Promise.allSettled(identities.map(identity => rooms.removeParticipant(room, identity, { revokeTokenTs: cutoff })));
            }
            try { await rooms.deleteRoom(room); }
            catch (error) { if (error.code !== 'not_found') throw error; }
        },
    };
}
