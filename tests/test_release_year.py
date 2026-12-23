import unittest

from app.release_year import display_title, recording_year


class ReleaseYearTests(unittest.TestCase):
    def test_prefer_recording_to_reissue_and_hide_ambiguous_dates(self):
        song = {'title': 'A song', 'year': '2014-03-05'}
        self.assertEqual(recording_year(song, {}), 2014)
        self.assertEqual(recording_year({}, {'date_source': 'release-tag', 'year': 1985}), 1985)
        for album in ('Greatest Hits', 'Remastered Edition', 'Compilation', 'Deluxe Edition'):
            song['album'] = album
            self.assertIsNone(recording_year(song, {}))
            original = {'date_source': 'original', 'year': 1985}
            self.assertEqual(recording_year(song, original), 1985)
            researched = dict(song, catalog_date_source='researched', catalog_year=1984)
            self.assertEqual(recording_year(researched, original), 1984)
        self.assertIsNone(recording_year({'title': 'A song (2014 Remaster)', 'year': '2014'}, {}))

    def test_omit_unknown_or_invalid_year_and_avoid_repeated_suffixes(self):
        for year in (None, '', False, 0, 1899, 9999, '1985-13-01', '19850', 'about 1985'):
            self.assertIsNone(recording_year({'year': year}, {}))
            self.assertEqual(display_title({'title': 'Song', 'release_year': year}), 'Song')
        for title in ('', 'Song (1985)', 'Song (1985) '):
            self.assertEqual(display_title({'title': title, 'release_year': 1985}), title)
        song = {'title': 'Song (Live)', 'release_year': 1985}
        self.assertEqual(display_title(song), 'Song (Live) (1985)')
        self.assertEqual(display_title(song, max_length=16), 'Song (Live)')
        self.assertEqual(song['title'], 'Song (Live)')
