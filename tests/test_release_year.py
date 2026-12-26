import unittest

from app.release_year import display_title, recording_year


class ReleaseYearTests(unittest.TestCase):
    def test_prefer_recording_to_reissue_and_hide_ambiguous_dates(self):
        song = {'title': 'A song', 'year': '2014-03-05'}
        self.assertIsNone(recording_year(song, {}))
        self.assertIsNone(recording_year({}, {'date_source': 'release-tag', 'year': 1985}))
        for album in ('Greatest Hits', 'Remastered Edition', 'Compilation', 'Deluxe Edition',
                      'The Very Best-Of', 'Gold', 'The Singles', 'Essential Artist'):
            song['album'] = album
            self.assertIsNone(recording_year(song, {}))
            original = {'date_source': 'original', 'year': 1985}
            self.assertEqual(recording_year(song, original), 1985)
            researched = dict(song, catalog_date_source='researched', catalog_year=1984)
            self.assertEqual(recording_year(researched, original), 1984)
        self.assertIsNone(recording_year({'title': 'A song (2014 Remaster)', 'year': '2014'}, {}))

    def test_unmarked_reissue_date_is_not_claimed_as_an_original_recording_year(self):
        track = {'title': 'Everybody Wants To Rule The World',
                 'album': 'Songs From the Big Chair', 'year': '2005'}
        self.assertIsNone(recording_year(track, {'date_source': 'release-tag', 'year': 2005}))
        self.assertEqual(recording_year(track, {'date_source': 'original', 'year': 1985}), 1985)
        track.update(catalog_year=1985, catalog_date_source='researched')
        self.assertEqual(recording_year(track, {'date_source': 'release-tag', 'year': 2005}), 1985)

    def test_omit_unknown_or_invalid_year_and_avoid_repeated_suffixes(self):
        for year in (None, '', False, 0, 1899, 9999, '1985-13-01', '1900-02-29', '19850', 'about 1985'):
            self.assertIsNone(recording_year(
                {'catalog_date_source': 'researched', 'catalog_year': year},
                {'date_source': 'original', 'year': year}))
            self.assertEqual(display_title({'title': 'Song', 'release_year': year}), 'Song')
        for title in ('', 'Song (1985)', 'Song (1985) ', 'Song (1984)', 'Song (1984) '):
            self.assertEqual(display_title({'title': title, 'release_year': 1985}), title)
        song = {'title': 'Song (Live)', 'release_year': 1985}
        self.assertEqual(display_title(song), 'Song (Live) (1985)')
        self.assertEqual(display_title(song, max_length=16), 'Song (Li… (1985)')
        self.assertEqual(song['title'], 'Song (Live)')

    def test_bounded_speaker_and_activity_titles_retain_a_complete_year(self):
        for limit in (76, 100, 200):
            for title in ('x' * 240, 'x' * 240 + ' (1984)'):
                track = {'title': title, 'release_year': 1985}
                rendered = display_title(track, max_length=limit)
                self.assertLessEqual(len(rendered), limit)
                self.assertTrue(rendered.endswith('(1984)' if title.endswith('(1984)') else '(1985)'))
                self.assertEqual(rendered.count('(198'), 1)
                self.assertEqual(track['title'], title)

    def test_invalid_recording_date_does_not_hide_valid_original_tag(self):
        track = {'catalog_date_source': 'researched', 'catalog_year': 9999,
                 'album': 'Greatest Hits', 'year': '2020'}
        self.assertEqual(recording_year(track, {'date_source': 'original', 'year': 1985}), 1985)
        track.pop('catalog_year')
        self.assertIsNone(recording_year(track, {'date_source': 'original', 'year': 0}))
        self.assertIsNone(recording_year({'album': 'Festival', 'album_artist': 'Various Artists', 'year': '2020'}, {}))

    def test_dates_and_presentation_do_not_mutate_the_metadata_inputs(self):
        from copy import deepcopy
        for date, expected in (('1985', 1985), ('1985-02', 1985), ('1985-02-28', 1985),
                               ('2000-02-29', 2000), ('1900-01-01', 1900)):
            self.assertEqual(recording_year({}, {'date_source': 'original', 'year': date}), expected)
        tracks = [{'title': "The Boys of Summer", 'catalog_year': 1984, 'catalog_date_source': 'researched'},
                  {'title': "Don't You (Forget About Me)", 'catalog_year': 1985, 'catalog_date_source': 'recording-original'},
                  {'title': '  Unknown year  ', 'album': 'Original album'}]
        before = deepcopy(tracks)
        for track, expected in zip(tracks, (1984, 1985, None)):
            year = recording_year(track, {})
            self.assertEqual(year, expected)
            result = display_title({**track, 'release_year': year})
            self.assertEqual(result, track['title'] if year is None else track['title'] + f' ({year})')
        self.assertEqual(tracks, before)
