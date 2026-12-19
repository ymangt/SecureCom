import { readFileSync } from 'node:fs';
import { RoomServiceClient, TrackSource } from 'livekit-server-sdk';

async function snapshot(client) {
    const rooms = (await client.listRooms()).filter(room => room.name.startsWith('securecom-'));
    const participants = (await Promise.all(
        rooms.map(room => client.listParticipants(room.name)),
    )).flat();
    const microphoneTracks = participants.flatMap(participant => participant.tracks)
        .filter(track => track.source === TrackSource.MICROPHONE && !track.muted);

    return { rooms: rooms.length, participants: participants.length, microphones: microphoneTracks.length };
}

try {
    // The simulator launcher writes this single key pair to its private local config.
    const config = readFileSync(process.env.SC_STATUS_DIR ? process.env.SC_STATUS_DIR+'/livekit-local.yaml' : new URL('./private/livekit-local.yaml', import.meta.url), 'utf8');
    const credentials = config.match(/^ {2}(demo-[0-9a-f]{16}): ([0-9a-f]{64})$/m);
    if (!credentials) throw new Error('Local LiveKit key pair unavailable');
    const [, apiKey, apiSecret] = credentials;
    const client = new RoomServiceClient('http://127.0.0.1:' + (config.match(/^port: ([0-9]+)$/m)?.[1] ?? 7880), apiKey, apiSecret, { requestTimeout: 3 });
    const counts = await snapshot(client).catch(error => {
        // Hang-up can remove a room between listing rooms and listing participants.
        if (error.code !== 'not_found') throw error;
        return snapshot(client);
    });

    console.log(`Rooms: ${counts.rooms} | Participants: ${counts.participants} | Active microphones: ${counts.microphones}`);
} catch {
    console.error('Could not read local LiveKit status. Start the simulator services with npm --prefix Backend start.');
    process.exitCode = 1;
}
