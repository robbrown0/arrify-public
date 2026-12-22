"""Asynchronous native Sonos usage receipts; never current-playback authority."""
import json


class SonosReporting:
    def __init__(self, service):
        self.service, self.a = service, service.a
        with self.a.lock:
            self.a.db.execute('''CREATE TABLE IF NOT EXISTS sonos_track_reports(
                family TEXT NOT NULL REFERENCES native_families(id) ON DELETE CASCADE,
                playback TEXT NOT NULL,report TEXT NOT NULL,object TEXT NOT NULL,
                kind TEXT NOT NULL,played_ms INTEGER NOT NULL,received INTEGER NOT NULL,
                PRIMARY KEY(family,playback,report,object))''')

    def receive(self, user, playback, data):
        if (not isinstance(playback, str) or not 1 <= len(playback) <= 1024
                or not isinstance(data, dict) or not isinstance(data.get('items'), list)
                or len(data['items']) > 100):
            raise ValueError('Invalid Sonos usage report.')
        with self.a.transaction():
            if not self.service.auth.family_valid(user['id'], user['family']):
                raise PermissionError('Link your Arrify account again.')
            for item in data['items']:
                if (not isinstance(item, dict) or item.get('type') not in ('update', 'final')
                        or type(item.get('durationPlayedMillis')) is not int
                        or not 0 <= item['durationPlayedMillis'] <= 7 * 86400000):
                    raise ValueError('Invalid Sonos usage item.')
                ident = item.get('objectId')
                kind, tid = self.service.unpack(ident)
                if kind != 'track':
                    raise ValueError('Invalid Sonos usage object.')
                # Deleted content can still have a delayed final receipt.
                int(tid)
                report = item.get('reportId')
                if report is not None and (not isinstance(report, str) or not 1 <= len(report) <= 512):
                    raise ValueError('Invalid Sonos usage reference.')
                if report is None:
                    report = json.dumps(item, sort_keys=True, separators=(',', ':'))
                self.a.db.execute('''INSERT INTO sonos_track_reports VALUES(?,?,?,?,?,?,?)
                    ON CONFLICT(family,playback,report,object) DO UPDATE SET
                      kind=CASE WHEN sonos_track_reports.kind='final' THEN 'final' ELSE excluded.kind END,
                      played_ms=max(sonos_track_reports.played_ms,excluded.played_ms),received=excluded.received''',
                    (user['family'], self.a.digest(playback), self.a.digest(report), ident,
                     item['type'], item['durationPlayedMillis'], int(self.service.auth.now())))
            self.a.db.execute('DELETE FROM sonos_track_reports WHERE received<?',
                              (int(self.service.auth.now()) - 30 * 86400,))
        # Reports arrive asynchronously, including after a source change. They
        # do not create a live session, drive Next, or write listening history.
        return {}
