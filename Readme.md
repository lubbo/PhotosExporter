March 2021, Andreas Bentele

# PhotosExporter

This is a headless program (with command line interface) to export all photos of the macOS Photos library to a filesystem folder. Like Apple's Time Machine, it backup's the data in folders containing full backups, while using hard links to minimize disk usage.

You may ask: why another backup solution in addition to Time Machine, which already backups my Photos library?
The answer is: Time Machine is one of the best backup solutions I know. But the macOS Photos Library has it's very special database structure - it's in parts file system based, but not intended to open it with any other program than Apple's Photos. Time Machine does nothing else but backup this database to an external disk. Backups are not portable to another system other than a Mac with Photos.

Using Time Machine to backup my photos is what I've done for many years till I lost some of the most important photos in my Photos library (maybe by own mistake). Because of Time Machine automatically removes old backups to get new disk space, the photos were also deleted from my backups. Fortunately I found the photos in a backup of my old Aperture library. This opened my eyes, so I decided to implement a small program which implements the following requirements, partly inspired by how Time Machine works:

* export all original and modified photos
* generate a human readable folder structure containing all folders and albums from the Photos library (usable with any other program on any platform)
* full exports: each export creates a new folder named after the current date
* make use of hard links whenever possible instead of copying files, to minimize additional disk usage e.g. due to consecutive full backups or photos contained in several albums
* never delete old backups (I want to be able to decide which old backups should be deleted, or if I want to buy a disk with more space for my backups)
* performance and robustness: the backup of my around 30.000 photos should be done in less than an hour (currently it takes around 30 minutes)
* keep it simple: no complex interface to configure things, no complex configuration
* provide two export modes: 1. Time Machine like backup, 2. snapshot export with no extra disk usage if export is on same file system

There are two possible general use cases:
* **Snapshot export** (`SnapshotFileSystemExport`): export all your photos, e.g. to share them with other programs or devices like your TV or other non-Apple devices, share them in the cloud etc.; if the export folder is on the same file system as the Photos Library, there is no extra disk usage
* **Incremental export** (`IncrementalFileSystemExport`): backup all your photos while keeping the previous backups, like with Time Machine (I would suggest to add a cron job to trigger it daily or weekly)

You also can combine both: export to local disk using a snapshot export. Make a backup using Time Machine to an external disk. Then use an incremental export to export the photos to the same external disk while using hard links to the already exported photos in the Time Machine backup instead of copying all photos again (see parameter baseExportPath for more details). 

I believe some other people who think backups are very important could make use of it as well, so I've decided to make the code open source. Any feedback is appreciated, especially pull requests with improvements.


# History

This program was not my first try. I've tried out some other solutions before, that didn't work at all:

* export photos within the Photos app; this didn't work because of several annoying bugs of Photos (I've already reported the bugs to Apple). Also the export in Photos doesn't fulfill the requirements discussed above.
* searched for another existing external solution including scripts, Objective-C or Swift based programs posted in the internet (and github); there were no real existing solutions but only some discussions on the same topic which showed me that this was not only a problem of me. I refused to use solutions which depend highly on re-engineering the photos sqlite database, because of they tend to break with each new Photos update.
* then I've written a script using the Applescript language which automates the Photos app and calls shell scripts to do the file system based things; while the script was rather expressive and short, it observed very bad performance and bad robustness because of annoying bugs in the Photos app and Apple's scripting architecture as well. Also the Photos API was rather limited at the time I used it.

The next step was to re-implement everything using Apple's latest programming language [Swift](https://developer.apple.com/swift/) and the [MediaLibrary Framework](https://developer.apple.com/documentation/medialibrary). The result was very robust, performant and maintainable compared to the previous solutions and worked with macOS Mojave.

Starting with macOS Catalina the MediaLibrary Framework had a bug which causes keywords cannot be requested from the Photos library any more. With macOS Big Sur, the MediaLibrary became deprecated. Therefore I've replaced the MediaLibrary Framework with the [PhotoKit](https://developer.apple.com/documentation/photokit). This framework has also some drawbacks, e.g. the performance is not really optimal and some information cannot be requested from the Photos library, e.g. keywords. To compensate for this, keywords and other data are loaded directly from the Photos sqlite database.  


# Usage

The program has no arguments and no user interface: it reads its configuration, runs every enabled plan and quits. The exit status is 0 when all plans succeeded, 1 when a plan failed or the configuration is invalid, 2 without access to the Photos library. Logs go to standard output and to the unified log (subsystem `de.bentele.PhotosExporter`).

To use it:
* create a YAML file ~/Library/Application Support/PhotosExporter/PhotosExporter.yaml and edit the content, e.g.:
```
---
plans:
  -
    type: SnapshotFileSystemExport
    enabled: false
    name: My export
    mediaObjectFilter:
      keywordWhiteList:
        - test
      keywordBlackList:
    targetFolder: /Users/<username>/Pictures/Fotos-Export/test
    deleteFlatPath: false
    exportOriginals: true
```
For settings attributes see the description below.
* checkout the github project, open it in Xcode. Then build and run the application. On the first run macOS asks for access to Photos.
* to keep the log of a run: `open -W --stdout ~/PhotosExporter.log -a <path>/PhotosExporter.app`

Normally, the exporter adds the timestamp of a photo to the exported photo's filename. Use the keyword "export-no-date" in Photos to omit the timestamp in the filename.

If you move the exported folder, be sure to recreate the `Latest` link, because it would be broken after moving the folders.

HEIC photos can additionally be exported as JPEG (`convertHeic2Jpg`). Each photo is converted once into a `.converted` folder and hard-linked into the albums; incremental exports reuse the JPEG of `Latest` when the photo hasn't changed.

If Photos lists an edited version of an asset but the file isn't on disk, the original is exported as current version and a warning names the asset.

Any failing file operation stops the plan: the `InProgress` folder stays, `Latest` and `Snapshot` are left untouched, and the error names the file. Before writing, the exporter checks that the target folder exists and is writable, that it supports hard links, that `baseExportPath` exists on the same volume, and that there is enough free space.

## Settings of the exporter

All settings can be applied to both export types, except where noted.

* plans: each plan is a configuration to export your photos. You can add one or multiple plans to export
* type: either `SnapshotFileSystemExport` or `IncrementalFileSystemExport`
* enabled: `true` or `false` - can be used to disable export configuration
* mediaObjectFilter: if defined, only photos based on whitelist / blacklist configuration are exported:
** keywordWhiteList: list with keywords of photos which should be exported
** keywordBlackList: list with keyword of photos which should not be exported
* exportOriginals: set to false if original photos should not be exported (default: true); original photos are the photos which are not edited
* exportCurrent: set to false if current photos should not be exported (default: true); current photo is either the original photo (e.g. in RAW format) if the photo isn't modified by the user, or the modified photo in jpeg format
* exportDerived: set to false if derived photos should not be exported (default: true); derived photos are the renderings (jpeg photos) which may contain user modifications
* convertHeic2Jpg: set to true to also export HEIC photos as JPEG (default: false)
* targetFolder: the folder the photos should be exported to
* baseExportPath (optional): the path to an already existing export folder on the same device; example: export all photos using a snapshot export to your local disk or SSD; create a backup using Time Machine; additionally export the photos using an incremental export to the same device as your Time Machine backup. Then you would set the baseExportPath to the export folder within your Time Machine backup, to link the exported photos with the photos of your Time Machine backup to save disk space.
* deleteFlatPath (only SnapshotFileSystemExport): true if the .flat and .converted folders should be deleted after the export (default:true; disable deleting if you want to use the export folder as base for an incremental export, see parameter baseExportPath)

# Supported platforms

* macOS 14 "Sonoma" or later (tested on macOS 26)

# Limitations

* only photos from the System Photos Library can be exported, not from any other Photos Library. This is due to restrictions of the PhotoKit API.
* only photos that are part of the users photos library are exported. Assets that originate from an iCloud shared album are ignored.
* smart albums are not exported. 

# Implementation

The app ([AppDelegate.swift](PhotosExporter/AppDelegate.swift)) is a thin shell around the Swift package [PhotosExporterCore](PhotosExporterCore), which holds all logic and its tests (`cd PhotosExporterCore && swift test`):

* `Library/`: reads assets and albums of the [System Photos Library](https://support.apple.com/en-us/HT204414) with [PhotoKit](https://developer.apple.com/documentation/photokit), keywords and titles from `Photos.sqlite` (opened read-only; table and column names are looked up in `Z_PRIMARYKEY`, so they survive schema changes of new Photos versions).
* `Plan/`: `ExportPlanner` computes every folder, copy, hard link, conversion, tag and date of an export in memory, without touching the disk. Earlier exports are indexed once, so "is this file unchanged?" is a lookup.
* `Execute/`: `ExportExecutor` runs the plan in phases (folders, copies one at a time for spinning disks, links, conversions, tags and dates); `IncrementalMode` and `SnapshotMode` publish the finished export.
* `Config/`: reads `PhotosExporter.yaml`.

The two modes are different:
* Incremental: a folder `InProgress` is created; the program copies all exported folders and files there. After the export of all files has succeeded, the folder is renamed to the current date formatted with the date pattern `yyyy-MM-dd HH-mm-ss`. Also a symbolic link (alias) to this folder named `Latest` is created to know which files to link on the next export. If an error occurs during the backup, the `InProgress` folder is left, until the next run of the program deletes it.
* Snapshot: it uses an `InProgress` folder, too. If the files of the Photos Library and the target folder are on the same file system, the files are not copied to the `InProgress` folder. Instead, hard links are created, to minimize disk usage. After the export of all files has succeeded, the folder is renamed to `Snapshot`, while the old `Snapshot` folder is removed before.

The main part - exporting the albums and photos - is done in two phases: the first phase is to export all original and modified photos to a folder named `.flat`. The second phase creates all sub-folders based on the folders and albums in the Photos Library.

This screenshot should give an idea about the generated folder structure:
![](/doc/filesystem-structure.png)

While exporting media files to the `.flat` folder, the program checks if a file has been changed since the last export, and uses a hard link in case the file hasn't been changed. This is done by comparing the media file in the Photos Library with the corresponding file in the `Latest` folder. While a comparison by something like a MD5 or SHA checksum would be the preferred way to check if the file content has been changed, I've decided to implement a simple comparison based on the file size for performance reasons.

As you can see, the snapshot mode is highly optimized to always keep the export directory on the same file system. If you backup your disk with Time Machine, no extra disk space is required because of the hard links. If photos are modified within the Photos app (or Photos recalculates the photos e.g. because of changed algorithms), the photos in the export directory may also be changed. For using the photos with other devices or programs, this behavior will be what you need. For backups on external drives it wouldn't be sufficient - therefore the incremental mode was designed.

