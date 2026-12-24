package backend;

import haxe.ds.Vector;
import haxe.Json;
import haxe.io.Bytes;
import haxe.zip.Entry;
import haxe.zip.Reader;
import haxe.zip.Uncompress;
import haxe.io.BytesInput;
import sys.FileSystem;
import sys.io.Process;
import backend.SongJson;
import lime.utils.Assets;

import backend.ClientPrefs;


import objects.Note;

using StringTools;

typedef SwagSong =
{
	var song:String;
	var notes:Array<SwagSection>;
	var events:Array<Array<Dynamic>>;
	var bpm:Float;
	var needsVoices:Bool;
	var speed:Float;
	var offset:Float;

	var player1:String;
	var player2:String;
	var gfVersion:String;
	var stage:String;
	var format:String;

	@:optional var isOldVersion:Bool;

	@:optional var gameOverChar:String;
	@:optional var gameOverSound:String;
	@:optional var gameOverLoop:String;
	@:optional var gameOverEnd:String;
	
	@:optional var disableNoteRGB:Bool;
	@:optional var screwYou:String;

	@:optional var arrowSkin:String;
	@:optional var splashSkin:String;
	@:optional var mania:Null<Int>;
}

typedef SwagSection =
{
	var sectionNotes:Array<Dynamic>;
	var sectionBeats:Float;
	var mustHitSection:Bool;
	@:optional var altAnim:Bool;
	@:optional var gfSection:Bool;
	@:optional var bpm:Float;
	@:optional var changeBPM:Bool;
}

class Song
{
	/**
	 * Recursively deletes a directory and all its contents
	 */
	static function deleteDirectoryRecursive(path:String):Void
	{
		#if !web
		if (!FileSystem.exists(path)) return;
		
		for (file in FileSystem.readDirectory(path))
		{
			var fullPath = '$path/$file';
			if (FileSystem.isDirectory(fullPath))
			{
				deleteDirectoryRecursive(fullPath);
			}
			else
			{
				FileSystem.deleteFile(fullPath);
			}
		}
		FileSystem.deleteDirectory(path);
		#end
	}

	public var song:String;
	public var notes:Array<SwagSection>;
	public var events:Array<Array<Dynamic>>;
	public var bpm:Float;
	public var needsVoices:Bool = true;
	public var arrowSkin:String;
	public var splashSkin:String;
	public var gameOverChar:String;
	public var gameOverSound:String;
	public var gameOverLoop:String;
	public var gameOverEnd:String;
	public var disableNoteRGB:Bool = false;
	public var speed:Float = 1;
	public var stage:String;
	public var player1:String = 'bf';
	public var player2:String = 'dad';
	public var gfVersion:String = 'gf';
	public var format:String = 'psych_v1';

	public static function convert(songJson:Dynamic) // Convert old charts to psych_v1 format
	{
		if(songJson.gfVersion == null)
		{
			songJson.gfVersion = songJson.player3;
			if(Reflect.hasField(songJson, 'player3')) Reflect.deleteField(songJson, 'player3');
		}

		var sectionsData:Array<SwagSection> = songJson.notes;
		var extractEvents:Bool = songJson.events == null;
		if(extractEvents) songJson.events = [];
		if(sectionsData == null) return;

		// Each section owns its note array, so conversion can run independently.
		// Event lists are merged on the main thread in chart order to preserve order.
		var sectionEvents:Array<Array<Array<Dynamic>>> = null;
		if(extractEvents)
		{
			sectionEvents = [];
			sectionEvents.resize(sectionsData.length);
		}

		SongJson.beginLoadingItems("旧形式譜面を変換中", sectionsData.length, 8);
		SongJson.parallelFor(sectionsData.length, 8, function(sectionIndex:Int)
		{
			var generatedEvents:Array<Array<Dynamic>> = convertSection(sectionsData[sectionIndex], extractEvents);
			if(extractEvents) sectionEvents[sectionIndex] = generatedEvents;
			SongJson.reportLoadingItem();
		});
		SongJson.completeLoadingWork();

		if(extractEvents)
		{
			for (eventsInSection in sectionEvents)
				if(eventsInSection != null)
					for (event in eventsInSection)
						songJson.events.push(event);
		}
	}

	static function convertSection(section:SwagSection, extractEvents:Bool):Array<Array<Dynamic>>
	{
		var generatedEvents:Array<Array<Dynamic>> = extractEvents ? [] : null;
		var beats:Null<Float> = cast section.sectionBeats;
		if (beats == null || Math.isNaN(beats))
		{
			section.sectionBeats = 4;
			if(Reflect.hasField(section, 'lengthInSteps')) Reflect.deleteField(section, 'lengthInSteps');
		}

		var notes:Array<Dynamic> = section.sectionNotes;
		if(extractEvents)
		{
			// Compact in place instead of repeatedly removing from the middle of
			// the array, which is quadratic for sections containing many events.
			var readIndex:Int = 0;
			var writeIndex:Int = 0;
			var originalLength:Int = notes.length;
			while(readIndex < originalLength)
			{
				var note:Array<Dynamic> = notes[readIndex];
				if(note[1] < 0)
					generatedEvents.push([note[0], [[note[2], note[3], note[4]]]]);
				else
				{
					notes[writeIndex] = note;
					writeIndex++;
				}
				readIndex++;
			}
			while(notes.length > writeIndex) notes.pop();
		}

		for (note in notes)
		{
			var gottaHitNote:Bool = (note[1] < 4) ? section.mustHitSection : !section.mustHitSection;
			note[1] = (note[1] % 4) + (gottaHitNote ? 0 : 4);

			if(note[3] != null && !Std.isOfType(note[3], String) && !Std.isOfType(note[3], Array) && note[3].cmpSpam == null)
				note[3] = Note.DEFAULT_NOTE_TYPES[note[3]]; //compatibility with Week 7 and 0.1-0.3 psych charts
		}
		return generatedEvents;
	}

	public static var chartPath:String;
	public static var loadedSongName:String;
	public static function loadFromJson(jsonInput:String, ?forPlay:Bool, ?folder:String):SwagSong
	{
		SongJson.skipChart = forPlay;
		folder = folder ?? jsonInput;
		PlayState.SONG = getChart(jsonInput, folder);

		loadedSongName = folder;
		chartPath = _lastPath;
		#if windows
		// prevent any saving errors by fixing the path on Windows (being the only OS to ever use backslashes instead of forward slashes for paths)
		chartPath = chartPath.replace('/', '\\');
		#end
		SongJson.setLoadingPhase("ステージ情報を読み込み中");
		StageData.loadDirectory(PlayState.SONG);
		SongJson.finishLoading(true);
		return PlayState.SONG;
	}

	static var _lastPath:String;
	public static function getChart(jsonInput:String, ?folder:String):SwagSong
	{
		folder = folder ?? jsonInput;
		SongJson.beginLoading(folder);
		SongJson.setLoadingPhase("譜面ファイルを読み込み中");
		try
		{
			var chart:SwagSong = getChartInternal(jsonInput, folder);
			if (chart == null)
				SongJson.finishLoading(false, "譜面データが見つかりません");
			else
				SongJson.finishLoading(true);
			return chart;
		}
		catch (e:Dynamic)
		{
			SongJson.finishLoading(false, Std.string(e));
			throw e;
		}
	}

	static function getChartInternal(jsonInput:String, ?folder:String):SwagSong
	{
		if(folder == null) folder = jsonInput;
		var rawData:String = null;
		
		var formattedFolder:String = Paths.formatToSongPath(folder);
		var formattedSong:String = Paths.formatToSongPath(jsonInput);
		_lastPath = Paths.json('$formattedFolder/$formattedSong');

		trace('[Song] Looking for chart at: $_lastPath');
		trace('[Song] Formatted folder: $formattedFolder, song: $formattedSong');

		if(NativeFileSystem.exists(_lastPath))
		{
			rawData = NativeFileSystem.getContent(_lastPath);
			trace('[Song] Found raw JSON, length: ${rawData != null ? rawData.length : 0}');
		}
		else
		{
			trace('[Song] Raw JSON not found at $_lastPath');
		}

		// Json Zip Reader: try loading from compressed archive if enabled and raw JSON not found
		if(rawData == null && ClientPrefs.data.jsonZipReader)
		{
			trace('[Song] jsonZipReader enabled, trying archives...');
			var archiveExtensions:Array<String> = ['.zip', '.7z', '.tar.xz', '.tar.gz', '.tar.zx', '.tgz', '.tar'];
			// Resolve WITH the extension attached so mod charts
			// (mods/<mod>/data/.../<song>.zip) are matched: modFolders checks the
			// full file name, and a base name without an extension never matches.
			// Both the plain `song` and `song.json` archive names are tried
			// (e.g. `tutorial.zip` and `tutorial.json.zip`).
			var nameVariants:Array<String> = ['$formattedSong', '$formattedSong.json'];
			for (nameVar in nameVariants)
			{
				for (ext in archiveExtensions)
				{
					var archivePath:String = Paths.getPath('data/$formattedFolder/$nameVar$ext');
					trace('[Song] Checking archive: $archivePath exists=${NativeFileSystem.existsAnywhere(archivePath)}');
					if(NativeFileSystem.existsAnywhere(archivePath))
					{
						rawData = readJsonFromArchive(archivePath, formattedSong + '.json');
						trace(rawData != null ? '[Song] readJsonFromArchive result: SUCCESS (${rawData.length} chars)' : '[Song] readJsonFromArchive result: FAILED');
						if (rawData != null) break;
					}
				}
				if (rawData != null) break;
			}
		}

		if(rawData == null) return null;

		SongJson.setLoadingPhase("譜面JSONを解析中");
		// Parse the base JSON file first (e.g., example.json)
		var baseSong:SwagSong = parseJSON(rawData, jsonInput);

		// Merge streaming split chart parts automatically (opt-in via ClientPrefs)
		// Supports sequential numeric suffix files:
		//  - song-2.json, song-3.json...
		//  - song-part2.json, song-part3.json...
		if(ClientPrefs.data.mergeStreaming)
		{
			var partNum:Int = 2;
			while(true)
			{
				var partData:String = null;
				var pathPatternA:String = Paths.json('$formattedFolder/$formattedSong-$partNum');
				var pathPatternB:String = Paths.json('$formattedFolder/$formattedSong-part$partNum');

				if(NativeFileSystem.exists(pathPatternA)) {
					partData = NativeFileSystem.getContent(pathPatternA);
				} else if(NativeFileSystem.exists(pathPatternB)) {
					partData = NativeFileSystem.getContent(pathPatternB);
				}

			if(partData != null) {
				var partSong:SwagSong = parseJSON(partData, jsonInput, null);
				if(partSong != null) {
						if(partSong.notes != null) {
							if(baseSong.notes == null) baseSong.notes = [];
							baseSong.notes = baseSong.notes.concat(partSong.notes);
						}
						if(partSong.events != null) {
							if(baseSong.events == null) baseSong.events = [];
							baseSong.events = baseSong.events.concat(partSong.events);
						}
					}
					partNum++;
				}
				else {
					break;
				}
			}
		}


		return baseSong;
	}

	/**
	 * Reads a JSON file from a compressed archive.
	 * Supports: .zip, .7z, .tar.xz, .tar.gz, .tar.zx, and nested archives.
	 * @param archivePath Path to the archive file
	 * @param fileName Name of the JSON file inside the archive
	 * @return The decompressed JSON string, or null if not found
	 */
	static function readJsonFromArchive(archivePath:String, fileName:String):Null<String>
	{
		// For zips, system 7z inflates at C speed. Pure-Haxe haxe.zip inflate is
		// ~10x slower on large charts (an 880MB chart took ~10.5s vs <1s with 7z).
		// Falls back to the native reader below if 7z is unavailable or fails.
		if (archivePath.toLowerCase().endsWith('.zip'))
		{
			var sysResult = readJsonFromZipSystem(archivePath, fileName);
			if (sysResult != null) return sysResult;
		}

		// Try native ZIP reading first
		var result = readJsonFromZip(archivePath, fileName);
		if (result != null) return result;

		// Try system decompression tools for other formats
		result = readJsonFromArchiveSystem(archivePath, fileName);
		if (result != null) return result;

		// Try nested archive extraction
		return readJsonFromNestedArchive(archivePath, fileName);
	}

	/**
	 * Extracts a zip with the system 7z tool (C-speed inflate) and reads the
	 * target JSON from the output. Nested archives are handled by
	 * findInExtractedDir, exactly like the other system-extracted formats.
	 */
	static function readJsonFromZipSystem(zipPath:String, fileName:String):Null<String>
	{
		#if !web
		var tempDir:String = 'temp_zip_sys_' + Math.round(Math.random() * 10000);
		FileSystem.createDirectory(tempDir);
		try
		{
			var proc = new Process('7z', ['e', '-y', zipPath, '-o' + tempDir]);
			var code:Int = proc.exitCode();
			// 0 = success, 1 = success with warnings
			if (code == 0 || code == 1)
			{
				var content:String = findInExtractedDir(tempDir, fileName);
				if (content != null)
				{
					deleteDirectoryRecursive(tempDir);
					return content;
				}
			}
		}
		catch (e:Dynamic)
		{
			trace('System zip extraction failed: $zipPath - $e');
		}
		try { deleteDirectoryRecursive(tempDir); } catch (e:Dynamic) {}
		#end
		return null;
	}

	/**
	 * Returns true if the file name is one of the supported archive formats.
	 */
	static function isArchiveFile(name:String):Bool
	{
		name = name.toLowerCase();
		return name.endsWith('.zip') || name.endsWith('.7z') || name.endsWith('.tar.xz')
			|| name.endsWith('.tar.gz') || name.endsWith('.tar.zx') || name.endsWith('.tgz')
			|| name.endsWith('.tar');
	}

	/**
	 * Recursively searches an extracted temp dir for the target JSON. Descends
	 * into subdirectories and recursively opens any archive files it finds, so
	 * arbitrarily nested archives (zip -> 7z -> tar.zx -> zip -> json) work.
	 */
	static function findInExtractedDir(tempDir:String, fileName:String):Null<String>
	{
		var files:Array<String> = FileSystem.readDirectory(tempDir);
		for (file in files)
		{
			var fullPath:String = '$tempDir/$file';
			if (FileSystem.isDirectory(fullPath))
			{
				var sub:String = findInExtractedDir(fullPath, fileName);
				if (sub != null) return sub;
				continue;
			}
			if (file == fileName)
			{
				var content:String = NativeFileSystem.getContentAnywhere(fullPath);
				if (content != null) return content;
				continue;
			}
			if (isArchiveFile(file))
			{
				var nestedResult:String = readJsonFromArchive(fullPath, fileName);
				if (nestedResult != null) return nestedResult;
			}
		}
		return null;
	}

	/**
	 * Native ZIP reading using haxe.zip
	 */
	static function readJsonFromZip(zipPath:String, fileName:String):Null<String>
	{
		trace('[Song] readJsonFromZip: path=$zipPath, file=$fileName');
		var zipBytes:Bytes = NativeFileSystem.getBytesAnywhere(zipPath);
		if (zipBytes == null) return null;

		try
		{
			var input = new haxe.io.BytesInput(zipBytes);
			var entries = Reader.readZip(input);
			
			for (entry in entries)
			{
				if (entry.fileName == fileName || entry.fileName.endsWith('/' + fileName))
				{
					// ZIP entries are raw DEFLATE (no zlib header), so we must inflate
					// with a negative window size. Uncompress.run expects a zlib header
					// and fails with "incorrect header check" on most real-world zips.
					var data:Bytes = entry.compressed ? inflateRaw(entry.data) : entry.data;
					return data.toString();
				}
			}

			// No direct JSON match: accept a single *.json entry as a fallback
			// (covers zips where the chart json is named differently).
			var jsonFallback:String = null;
			for (entry in entries)
			{
				if (entry.fileName.endsWith('.json'))
				{
					if (jsonFallback != null) { jsonFallback = null; break; }
					jsonFallback = entry.fileName;
				}
			}
			if (jsonFallback != null)
			{
				for (entry in entries)
				{
					if (entry.fileName == jsonFallback)
					{
						var data:Bytes = entry.compressed ? inflateRaw(entry.data) : entry.data;
						return data.toString();
					}
				}
			}

			// No JSON found — the zip may contain nested archives (zip -> 7z -> tar.xz -> json).
			return readNestedFromZipEntries(entries, zipPath, fileName);
		}
		catch (e:Dynamic)
		{
			trace('Failed to read JSON from zip: $zipPath - $e');
		}
		return null;
	}

	/**
	 * Extracts archive entries from a zip to a temp dir and recursively reads
	 * the target JSON from the nested archive (e.g. zip -> 7z -> tar.xz -> json).
	 */
	static function readNestedFromZipEntries(entries:List<Entry>, zipPath:String, fileName:String):Null<String>
	{
		#if !web
		var tempDir:String = 'temp_zip_nested_' + Math.round(Math.random() * 10000);
		FileSystem.createDirectory(tempDir);
		try
		{
			for (entry in entries)
			{
				if (isArchiveFile(entry.fileName))
				{
					var data:Bytes = entry.compressed ? inflateRaw(entry.data) : entry.data;
					var name:String = entry.fileName.split('/').pop();
					var fullPath:String = '$tempDir/$name';
					sys.io.File.saveBytes(fullPath, data);
					var nestedResult = readJsonFromArchive(fullPath, fileName);
					if (nestedResult != null)
					{
						deleteDirectoryRecursive(tempDir);
						return nestedResult;
					}
				}
			}
		}
		catch (e:Dynamic)
		{
			trace('Nested archives inside zip failed: $zipPath - $e');
		}
		try { deleteDirectoryRecursive(tempDir); } catch (e:Dynamic) {}
		#end
		return null;
	}

	/**
	 * Inflates raw DEFLATE data (window bits -15, i.e. no zlib header),
	 * as used by ZIP file entries.
	 */
	static function inflateRaw(data:Bytes):Bytes
	{
		#if cpp
		var u = new Uncompress(-15);
		var bufsize:Int = 1 << 16;
		var tmp = Bytes.alloc(bufsize);
		var buffer = new haxe.io.BytesBuffer();
		var pos:Int = 0;
		u.setFlushMode(haxe.zip.FlushMode.SYNC);
		while (true)
		{
			var r = u.execute(data, pos, tmp, 0);
			buffer.addBytes(tmp, 0, r.write);
			pos += r.read;
			if (r.done) break;
		}
		u.close();
		return buffer.getBytes();
		#else
		return Uncompress.run(data);
		#end
	}

	/**
	 * Uses system commands (7z, tar) to extract from archives
	 */
	static function readJsonFromArchiveSystem(archivePath:String, fileName:String):Null<String>
	{
		trace('[Song] readJsonFromArchiveSystem: archive=$archivePath, file=$fileName');
		#if !web
		var tempDir:String = 'temp_extract_' + Math.round(Math.random() * 10000);
		FileSystem.createDirectory(tempDir);

		try
		{
			var ext:String = archivePath.toLowerCase();
			var cmd:String = null;
			var args:Array<String> = [];

			if (ext.endsWith('.7z'))
			{
				cmd = '7z';
				args = ['e', '-y', archivePath, '-o' + tempDir];
			}
			else if (ext.endsWith('.tar.xz') || ext.endsWith('.tar.zx') || ext.endsWith('.tar.gz') || ext.endsWith('.tgz') || ext.endsWith('.tar'))
			{
				cmd = 'tar';
				if (ext.endsWith('.xz') || ext.endsWith('.zx'))
					args = ['-xJf', archivePath, '-C', tempDir];
				else if (ext.endsWith('.gz') || ext.endsWith('.tgz'))
					args = ['-xzf', archivePath, '-C', tempDir];
				else
					args = ['-xf', archivePath, '-C', tempDir];
			}

			if (cmd != null)
			{
				var proc = new Process(cmd, args);
				proc.exitCode(); // block until the extraction is done

				// Find the JSON directly or through any nested archives/dirs
				var content:String = findInExtractedDir(tempDir, fileName);
				if (content != null)
				{
					deleteDirectoryRecursive(tempDir);
					return content;
				}
			}
		}
		catch (e:Dynamic)
		{
			trace('System extraction failed: $archivePath - $e');
		}

		try { deleteDirectoryRecursive(tempDir); } catch (e:Dynamic) {}
		#end

		return null;
	}

	/**
	 * Handles nested archives (e.g., .zip inside .7z, .tar inside .zip)
	 */
	static function readJsonFromNestedArchive(archivePath:String, fileName:String):Null<String>
	{
		trace('[Song] readJsonFromNestedArchive: archive=$archivePath, file=$fileName');
		#if !web
		var tempDir:String = 'temp_nested_' + Math.round(Math.random() * 10000);
		FileSystem.createDirectory(tempDir);

		try
		{
			var ext:String = archivePath.toLowerCase();
			var cmd:String = null;
			var args:Array<String> = [];

			if (ext.endsWith('.7z'))
			{
				cmd = '7z';
				args = ['e', '-y', archivePath, '-o' + tempDir];
			}
			else if (ext.endsWith('.tar.xz') || ext.endsWith('.tar.zx') || ext.endsWith('.tar.gz') || ext.endsWith('.tgz'))
			{
				cmd = 'tar';
				if (ext.endsWith('.xz') || ext.endsWith('.zx'))
					args = ['-xJf', archivePath, '-C', tempDir];
				else if (ext.endsWith('.gz') || ext.endsWith('.tgz'))
					args = ['-xzf', archivePath, '-C', tempDir];
			}

			if (cmd != null)
			{
				var proc = new Process(cmd, args);
				proc.exitCode(); // block until the extraction is done

				// Find the JSON directly or through any nested archives/dirs
				var content:String = findInExtractedDir(tempDir, fileName);
				if (content != null)
				{
					deleteDirectoryRecursive(tempDir);
					return content;
				}
			}
		}
		catch (e:Dynamic)
		{
			trace('Nested archive extraction failed: $archivePath - $e');
		}

		try { deleteDirectoryRecursive(tempDir); } catch (e:Dynamic) {}
		#end

		return null;
	}

	public static function parseJSON(rawData:String, ?nameForError:String = null, ?convertTo:String = 'psych_v1'):SwagSong
	{
		var isOldVer:Vector<Bool> = new Vector(2);
		var songJson:SwagSong = cast SongJson.parseParallel(rawData, 8);
		if (SongJson.lastParseMode == "parallel")
			trace("[Song] Parsed " + SongJson.lastParseSections + " sections with " + SongJson.lastParseWorkers
				+ " threads in " + Std.int(SongJson.lastParseMilliseconds) + " ms");

		if(Reflect.hasField(songJson, 'song'))
		{
			isOldVer[0] = true;
			var subSong:SwagSong = Reflect.field(songJson, 'song');
			if(subSong != null && Type.typeof(subSong) == TObject)
				songJson = subSong;
		} else isOldVer[0] = false;

		if(convertTo != null && convertTo.length > 0)
		{
			var fmt:String = songJson.format;
			if(fmt == null)
			{
				fmt = songJson.format = 'unknown';
				isOldVer[1] = true;
				if (isOldVer[0] && isOldVer[1]) songJson.isOldVersion = true;
			}

			switch(convertTo)
			{
				case 'psych_v1':
					if(!fmt.startsWith('psych_v1')) //Convert to Psych 1.0 format
					{
						#if debug trace('converting chart $nameForError with format $fmt to psych_v1 format...'); #end
						songJson.format = 'psych_v1_convert';
						convert(songJson);
					}
			}
		}
		return songJson;
	}

	// Call this function from your ChartingState whenever you save a song
	public static function saveChart(songData:SwagSong, jsonInput:String, ?folder:String):Void
	{
		if(folder == null) folder = jsonInput;
		var formattedFolder:String = Paths.formatToSongPath(folder);
		var formattedSong:String = Paths.formatToSongPath(jsonInput);

		// 1.99 GB threshold in bytes. (Change this to something small like 2 * 1024 * 1024 for testing!)
		var maxBytes:Float = 1.99 * 1024 * 1024 * 1024; 

		// Create a dynamic template containing everything EXCEPT notes and events
		var template:Dynamic = {};
		for(field in Reflect.fields(songData)) {
			if(field != "notes" && field != "events") {
				Reflect.setField(template, field, Reflect.field(songData, field));
			}
		}

		var totalSections:Int = (songData.notes != null) ? songData.notes.length : 0;
		var totalEvents:Int = (songData.events != null) ? songData.events.length : 0;

		var currentPart:Int = 1;
		var sectionIndex:Int = 0;
		var eventIndex:Int = 0;

		// Keep filling up chunks until all data points are assigned to a file
		while(sectionIndex < totalSections || eventIndex < totalEvents)
		{
			var chunk:SwagSong = cast Reflect.copy(template);
			chunk.notes = [];
			chunk.events = [];

			var currentBytes:Int = 0;

			while(sectionIndex < totalSections || eventIndex < totalEvents)
			{
				if(sectionIndex < totalSections) {
					chunk.notes.push(songData.notes[sectionIndex]);
					sectionIndex++;
				}
				if(eventIndex < totalEvents) {
					chunk.events.push(songData.events[eventIndex]);
					eventIndex++;
				}

				// Generate test string wrapped under the standard "song" object layout
				var wrappedData:Dynamic = { song: chunk };
				var checkString:String = haxe.Json.stringify(wrappedData, null, "\t");
				
				currentBytes = haxe.io.Bytes.ofString(checkString).length;

				// If we step over the targeted boundary, halt this part and leave remaining elements for the next file
				if(currentBytes >= maxBytes && (sectionIndex < totalSections || eventIndex < totalEvents)) {
					break;
				}
			}

			// Format proper naming paths depending on file sequence
			var path:String = "";
			if(currentPart == 1) {
				path = Paths.json('$formattedFolder/$formattedSong');
			} else {
				path = Paths.json('$formattedFolder/$formattedSong-$currentPart');
			}

			#if windows
			path = path.replace('/', '\\');
			#end

			var finalWrapped:Dynamic = { song: chunk };
			var finalJsonStr:String = haxe.Json.stringify(finalWrapped, null, "\t");

			#if sys
			sys.io.File.saveContent(path, finalJsonStr);
			#else
			NativeFileSystem.saveContent(path, finalJsonStr); 
			#end

			currentPart++;
		}
		
		#if debug
		trace('Chart successfully split and saved across ' + (currentPart - 1) + ' files.');
		#end
	}
}
