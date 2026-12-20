# photo-tools

Two jobs for the home Immich server. Nothing here permanently deletes anything.

## Weekly review albums (`photo-tools review`)

Every Sunday at 5 AM, for each Immich account, it looks at photos added since the last run and fills two albums:

- **Review: Blurry or dark:** blur score (OpenCV Laplacian variance) and brightness of Immich's preview image. The threshold is cautious, so only clearly blurry or very dark shots land here.
- **Review: Screenshots & documents:** screenshot file names and PNGs with no camera info, plus Immich's smart search for screenshots, documents, receipts, whiteboards and QR codes (the top 40 matches for each).

You open the album in the Immich app, select what you don't want and delete it, which sends it to Immich's trash. Photos you keep can simply stay in the album, or be taken out; the job never adds the same photo twice.

Near-identical photos (bursts, the same shot twice) are best handled on Immich's own **Utilities > Duplicates** page, which already groups them and lets you keep the best one.

## Nightly video shrinking (`photo-tools shrink`)

At 00:30 each night it looks for videos uploaded at least 45 days ago that are above 6 Mbps or taller than 1080p, and for each one:

1. makes a 1080p HEVC copy at about 3 Mbps with AAC sound, keeping the date, place and phone details (Intel graphics when available),
2. checks the copy (length, sound, orientation) and keeps it only if it is at least 30% smaller,
3. uploads the copy to Immich, copies albums, favourite status and shared links over to it,
4. moves the original to Immich's trash, where it can be restored for 30 days.

It skips HDR videos, videos in the album **Keep full quality**, the Locked folder, archived items and motion-photo clips.

### Why it uploads a new copy instead of swapping the file

Immich 3 and later check every original file's checksum each night. Swapping the file on disk would flag every shrunk video as damaged, and changing the checksum to match would make the phones upload the full-size original again.

### The catch with phones

A phone that still has the full-size original can upload it again once Immich empties its trash (30 days after the shrink), because Immich no longer has a file with that checksum. The job notices this and leaves the re-uploaded copy alone, but the space is lost again. To avoid it, the original should be gone from the phone before Immich empties its trash, for example by using the Immich app's Free up space for older items. The 45-day wait gives time for that.

## Test first (`photo-tools shrink-test`)

Picks up to 3 short, large videos, makes copies at 2 Mbps and 4 Mbps, and puts the originals and the copies in an album **Shrink test**, with the sizes printed. Compare them on the phone, choose a level, then run `photo-tools shrink-test --cleanup`, which moves only the test copies to the trash.

## Files

- `/etc/home-server/immich-keys.conf`: one `name=APIKEY` line per account, readable only by root.
- `/etc/home-server/photo-tools.conf`: optional settings.
- `/var/log/home-server/photo-tools.log`: what each run did.
- Timers: `photo-review.timer`, `photo-shrink.timer` (both off after install).
