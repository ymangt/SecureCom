// Pin one fixture profile before parsing any peer or service data.
export const suite = process.env.SC_TEST_SUITE ?? '0001';
if (!['0001','0002'].includes(suite)) throw new Error('unknown fixture profile');
export const otherSuite = suite === '0001' ? '0002' : '0001';
