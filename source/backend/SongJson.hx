// Original code is haxe.format.JsonParser.hx

/* 
 * Copyright (C)2005-2019 Haxe Foundation
 *
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the "Software"),
 * to deal in the Software without restriction, including without limitation
 * the rights to use, copy, modify, merge, publish, distribute, sublicense,
 * and/or sell copies of the Software, and to permit persons to whom the
 * Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in
 * all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
 * FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
 * DEALINGS IN THE SOFTWARE.
 */

package backend;

import hrk.Eseq;
import haxe.Timer;
import haxe.ds.Vector;
#if cpp
import sys.thread.FixedThreadPool;
import sys.thread.Lock;
import sys.thread.Mutex;
#end

/**
	An implementation of JSON parser in Haxe.

	This class is used by `haxe.Json` when native JSON implementation
	is not available.

	@see https://haxe.org/manual/std-Json-parsing.html
**/
#if cpp
@:headerCode('#include <thread>')
#end
class SongJson {
	/**
		Parses given JSON-encoded `str` and returns the resulting object.

		JSON objects are parsed into anonymous structures and JSON arrays
		are parsed into `Array<Dynamic>`.

		If given `str` is not valid JSON, an exception will be thrown.

		If `str` is null, the result is unspecified.
	**/
	static public inline function parse(str:String):Dynamic {
		return new SongJson(str, skipChart, log).doParse();
	}

	/** Parse metadata on the caller while independent notes sections use worker threads. */
	public static function parseParallel(str:String, ?maxThreads:Int = 8):Dynamic {
		var started:Float = Timer.stamp();
		lastParseMode = "single";
		lastParseWorkers = 1;
		lastParseSections = 0;
		lastParseChars = str == null ? 0 : str.length;
		beginParseProgress(lastParseChars);
		setLoadingPhase("譜面構造を確認中");

		if (str == null) {
			var emptyResult:Dynamic = new SongJson(str, skipChart, log).doParse();
			completeParseProgress();
			return emptyResult;
		}

		#if cpp
		if (skipChart || str.length < PARALLEL_MIN_CHART_SIZE || maxThreads < 2)
			return parseSingle(str, skipChart, started);

		var bounds:Array<Int> = findNotesArray(str);
		if (bounds == null) return parseSingle(str, false, started);

		var sections:Array<Array<Int>> = findArrayItems(str, bounds[0] + 1, bounds[1]);
		lastParseSections = sections.length;
		if (sections.length < 2) return parseSingle(str, false, started);

		var workerCount:Int = workerCountFor(maxThreads, sections.length);
		if (workerCount < 1) return parseSingle(str, false, started);
		setLoadingPhase("譜面セクションを並列解析中");
		setLoadingWorkers(workerCount + 1);

		var chunks:Array<Array<Int>> = partitionItems(sections, workerCount);
		workerCount = chunks.length;
		if (workerCount < 1) return parseSingle(str, false, started);

		var parsed:Array<Array<Dynamic>> = [];
		parsed.resize(workerCount);
		var errors:Array<String> = [];
		errors.resize(workerCount);
		var launched:Array<Bool> = [];
		launched.resize(workerCount);
		var completion:Lock = new Lock();
		var mutex:Mutex = new Mutex();
		var workerPool:FixedThreadPool = null;
		try {
			workerPool = new FixedThreadPool(workerCount);
		}
		catch (e:Dynamic) {
			return parseSingle(str, false, started);
		}

		for (i in 0...workerCount) {
			var workerIndex:Int = i;
			var rangeStart:Int = chunks[i][0];
			var rangeEnd:Int = chunks[i][1];
			try {
				workerPool.run(function() {
					parseChunkWorker(str, rangeStart, rangeEnd, workerIndex, parsed, errors, mutex, completion);
				});
				launched[i] = true;
			}
			catch (e:Dynamic) {
				errors[i] = "Worker scheduling failed: " + Std.string(e);
			}
		}

		// Keep the large notes payload in the original immutable string.
		var skeleton:String = str.substr(0, bounds[0]) + "[]" + str.substr(bounds[1] + 1);
		var root:Dynamic = null;
		var rootError:Dynamic = null;
		try {
			root = new SongJson(skeleton, false, false).doParse();
		}
		catch (e:Dynamic) {
			rootError = e;
		}

		for (i in 0...workerCount)
			if (launched[i]) completion.wait();

		if (workerPool != null) workerPool.shutdown();
		if (rootError != null) throw rootError;

		var failed:Bool = false;
		for (error in errors) if (error != null) failed = true;
		if (!failed) {
			var notes:Array<Dynamic> = [];
			for (part in parsed) {
				if (part == null) { failed = true; break; }
				for (section in part) notes.push(section);
			}
			if (!failed && attachNotes(root, notes)) {
				lastParseMode = "parallel";
				lastParseWorkers = workerCount + 1;
				lastParseMilliseconds = (Timer.stamp() - started) * 1000;
				completeParseProgress();
				#if debug
				trace("[ChartParser] parallel: " + lastParseSections + " sections, " + lastParseWorkers
					+ " threads, " + lastParseChars + " chars, " + lastParseMilliseconds + " ms");
				#end
				return root;
			}
		}

		// Retry the established parser if an uncommon layout cannot be chunked.
		return parseSingle(str, false, started);
		#else
		return parseSingle(str, skipChart, started);
		#end
	}

	public static var skipChart:Bool = false;
	public static var log:Bool = true;
	public static var lastParseMode:String = "single";
	public static var lastParseWorkers:Int = 1;
	public static var lastParseSections:Int = 0;
	public static var lastParseChars:Int = 0;
	public static var lastParseMilliseconds:Float = 0;
	static inline var PARALLEL_MIN_CHART_SIZE:Int = 512 * 1024;

	// Chart-loading diagnostics consumed by the FPS overlay.
	public static var loadingActive:Bool = false;
	public static var loadingPhase:String = "";
	public static var loadingLabel:String = "";
	public static var loadingBytes:Int = 0;
	public static var loadingTotalBytes:Int = 0;
	public static var loadingWorkers:Int = 1;
	public static var loadingItemsDone:Int = 0;
	public static var loadingItemsTotal:Int = 0;
	public static var loadingSummary:String = "";
	public static var loadingFinishedAt:Float = 0;
	static var loadingStartedAt:Float = 0;
	#if cpp
	static var loadingMutex:Mutex = new Mutex();
	#end

	public static function beginLoading(label:String):Void {
		#if cpp
		loadingMutex.acquire();
		#end
		loadingActive = true;
		loadingLabel = label == null || label.length == 0 ? "譜面" : label;
		loadingPhase = "ファイルを確認中";
		loadingBytes = 0;
		loadingTotalBytes = 0;
		loadingWorkers = 1;
		loadingItemsDone = 0;
		loadingItemsTotal = 0;
		loadingSummary = "";
		lastParseMode = "single";
		lastParseWorkers = 1;
		lastParseSections = 0;
		lastParseChars = 0;
		lastParseMilliseconds = 0;
		loadingStartedAt = Timer.stamp();
		#if cpp
		loadingMutex.release();
		#end
	}

	public static function setLoadingPhase(phase:String):Void {
		#if cpp
		loadingMutex.acquire();
		#end
		loadingActive = true;
		loadingPhase = phase;
		loadingItemsDone = 0;
		loadingItemsTotal = 0;
		#if cpp
		loadingMutex.release();
		#end
	}

	public static function beginParseProgress(totalChars:Int):Void {
		#if cpp
		loadingMutex.acquire();
		#end
		loadingActive = true;
		loadingPhase = "譜面JSONを解析中";
		loadingBytes = 0;
		loadingTotalBytes = totalChars;
		loadingWorkers = 1;
		loadingItemsDone = 0;
		loadingItemsTotal = 0;
		#if cpp
		loadingMutex.release();
		#end
	}

	public static function setLoadingWorkers(count:Int):Void {
		#if cpp
		loadingMutex.acquire();
		#end
		loadingWorkers = count < 1 ? 1 : count;
		#if cpp
		loadingMutex.release();
		#end
	}

	public static function addLoadingBytes(count:Int):Void {
		if (count <= 0) return;
		#if cpp
		loadingMutex.acquire();
		#end
		if (loadingActive && loadingTotalBytes > 0)
			loadingBytes = Std.int(Math.min(loadingTotalBytes, loadingBytes + count));
		#if cpp
		loadingMutex.release();
		#end
	}

	public static function beginLoadingItems(phase:String, total:Int, maxThreads:Int):Void {
		#if cpp
		loadingMutex.acquire();
		#end
		loadingActive = true;
		loadingPhase = phase;
		loadingItemsDone = 0;
		loadingItemsTotal = total;
		loadingBytes = 0;
		loadingTotalBytes = 0;
		#if cpp
		loadingMutex.release();
		#end
		setLoadingWorkers(workerCountFor(maxThreads, total) + 1);
	}

	public static function reportLoadingItem():Void {
		#if cpp
		loadingMutex.acquire();
		#end
		if (loadingActive && loadingItemsTotal > 0)
			loadingItemsDone = Std.int(Math.min(loadingItemsTotal, loadingItemsDone + 1));
		#if cpp
		loadingMutex.release();
		#end
	}

	public static function completeLoadingWork():Void {
		#if cpp
		loadingMutex.acquire();
		#end
		if (loadingItemsTotal > 0) loadingItemsDone = loadingItemsTotal;
		loadingItemsTotal = 0;
		loadingPhase = "譜面データを準備中";
		#if cpp
		loadingMutex.release();
		#end
	}

	static function completeParseProgress():Void {
		#if cpp
		loadingMutex.acquire();
		#end
		if (loadingTotalBytes > 0) loadingBytes = loadingTotalBytes;
		loadingPhase = "JSON解析完了";
		#if cpp
		loadingMutex.release();
		#end
	}

	public static function finishLoading(success:Bool, ?details:String = ""):Void {
		#if cpp
		loadingMutex.acquire();
		#end
		loadingActive = false;
		loadingFinishedAt = Timer.stamp();
		var elapsed:Float = loadingStartedAt > 0 ? loadingFinishedAt - loadingStartedAt : 0;
		var threadText:String = loadingWorkers + "スレッド";
		loadingSummary = (success ? "読込完了" : "読込失敗")
			+ (loadingLabel.length > 0 ? " | " + loadingLabel : "")
			+ " | " + threadText
			+ (lastParseMilliseconds > 0 ? " | 解析 " + Std.int(lastParseMilliseconds) + " ms" : "")
			+ (elapsed > 0 ? " | 合計 " + Std.int(elapsed * 1000) + " ms" : "")
			+ (details != null && details.length > 0 ? " | " + details : "");
		loadingPhase = success ? "完了" : "失敗";
		#if cpp
		loadingMutex.release();
		#end
	}

	public static function getLoadingInfo():Null<String> {
		#if cpp
		loadingMutex.acquire();
		#end
		var active:Bool = loadingActive;
		var label:String = loadingLabel;
		var phase:String = loadingPhase;
		var bytes:Int = loadingBytes;
		var totalBytes:Int = loadingTotalBytes;
		var workers:Int = loadingWorkers;
		var done:Int = loadingItemsDone;
		var totalItems:Int = loadingItemsTotal;
		var summary:String = loadingSummary;
		var finishedAt:Float = loadingFinishedAt;
		#if cpp
		loadingMutex.release();
		#end

		if (active) {
			var progressText:String = "";
			if (totalItems > 0)
				progressText = " " + Std.int(done / totalItems * 100) + "%";
			else if (totalBytes > 0)
				progressText = " " + Std.int(bytes / totalBytes * 100) + "%";
			return "譜面: " + label + " | " + phase + progressText + " | " + workers + "スレッド";
		}
		if (summary.length > 0 && Timer.stamp() - finishedAt <= 12)
			return summary;
		return null;
	}

	/**
	 * Returns the number of background workers while reserving one thread for
	 * the caller. maxThreads therefore describes the total CPU-thread budget.
	 */
	public static function workerCountFor(maxThreads:Int, taskCount:Int):Int {
		#if cpp
		if (maxThreads < 2 || taskCount < 2) return 0;
		var cpuCount:Int = hardwareThreads();
		if (cpuCount < 2) return 0;
		var totalThreadLimit:Int = Std.int(Math.min(maxThreads, cpuCount));
		return Std.int(Math.min(taskCount - 1, Math.min(7, totalThreadLimit - 1)));
		#else
		return 0;
		#end
	}

	/**
	 * Runs independent tasks across the caller and a bounded worker pool.
	 * Results should be written to distinct indexes to preserve deterministic
	 * ordering without contended writes.
	 */
	public static function parallelFor(count:Int, maxThreads:Int, task:Int->Void):Void {
		if (count <= 0) return;

		#if cpp
		var workerCount:Int = workerCountFor(maxThreads, count);
		if (workerCount > 0) {
			var totalThreads:Int = workerCount + 1;
			var pool:FixedThreadPool = null;
			try {
				pool = new FixedThreadPool(workerCount);
			}
			catch (e:Dynamic) {
				for (i in 0...count) task(i);
				return;
			}

			var completion:Lock = new Lock();
			var launched:Array<Bool> = [];
			launched.resize(workerCount);
			var errors:Array<Dynamic> = [];
			errors.resize(workerCount);

			for (i in 0...workerCount) {
				var workerIndex:Int = i;
				try {
					pool.run(function() {
						try {
							var taskIndex:Int = workerIndex + 1;
							while (taskIndex < count) {
								task(taskIndex);
								taskIndex += totalThreads;
							}
						}
						catch (e:Dynamic) {
							errors[workerIndex] = e;
						}
						completion.release();
					});
					launched[workerIndex] = true;
				}
				catch (e:Dynamic) {
					errors[workerIndex] = e;
				}
			}

			var mainError:Dynamic = null;
			try {
				var taskIndex:Int = 0;
				while (taskIndex < count) {
					task(taskIndex);
					taskIndex += totalThreads;
				}
			}
			catch (e:Dynamic) {
				mainError = e;
			}

			for (i in 0...workerCount)
				if (launched[i]) completion.wait();

			pool.shutdown();

			// A failed queue submission leaves only that worker's strided tasks
			// unclaimed. Run those on the caller after all submitted jobs finish.
			for (i in 0...workerCount) {
				if (!launched[i]) {
					var taskIndex:Int = i + 1;
					while (taskIndex < count) {
						task(taskIndex);
						taskIndex += totalThreads;
					}
				}
			}

			if (mainError != null) throw mainError;
			for (error in errors)
				if (error != null) throw error;
			return;
		}
		#end

		for (i in 0...count) task(i);
	}

	var str:String;
	var pos:Int;
	var limit:Int;
	var time:Float = Timer.stamp();
	var progressReportedPosition:Int = 0;
	var skipNotes:Bool;
	var showProgressOutput:Bool;

	function new(str:String, ?skipNotes:Bool = false, ?showProgressOutput:Bool = true, ?start:Int = 0, ?end:Int = -1) {
		this.str = str;
		this.pos = start;
		this.progressReportedPosition = start;
		this.limit = end < 0 ? (str == null ? 0 : str.length) : end;
		this.skipNotes = skipNotes;
		this.showProgressOutput = showProgressOutput;
		this.bracketMode = 0;
	}

	static function parseSingle(str:String, skipNotes:Bool, started:Float):Dynamic {
		beginParseProgress(str == null ? 0 : str.length);
		setLoadingPhase("譜面JSONを単独解析中");
		setLoadingWorkers(1);
		var parsed = new SongJson(str, skipNotes, log).doParse();
		lastParseMode = "single";
		lastParseWorkers = 1;
		lastParseMilliseconds = (Timer.stamp() - started) * 1000;
		completeParseProgress();
		return parsed;
	}

	#if cpp
	@:functionCode('return std::thread::hardware_concurrency();')
	static function hardwareThreads():Int {
		return 2;
	}

	static function parseChunkWorker(source:String, start:Int, end:Int, index:Int,
		parsed:Array<Array<Dynamic>>, errors:Array<String>, mutex:Mutex, completion:Lock):Void {
		var result:Array<Dynamic> = null;
		var error:String = null;
		try {
			result = parseArrayRange(source, start, end);
		}
		catch (e:Dynamic) {
			error = Std.string(e);
		}
		mutex.acquire();
		parsed[index] = result;
		errors[index] = error;
		mutex.release();
		completion.release();
	}

	static function parseArrayRange(source:String, start:Int, end:Int):Array<Dynamic> {
		return new SongJson(source, false, false, start, end).doParseArrayRange();
	}

	// Only the chart-root notes property or legacy song.notes is eligible.
	static function findNotesArray(source:String):Array<Int> {
		var objectKeys:Array<String> = [];
		var pendingKeys:Array<String> = [];
		var i:Int = 0;
		while (i < source.length) {
			var current:Int = StringTools.fastCodeAt(source, i);
			if (current == '"'.code) {
				var keyStart:Int = ++i;
				var escaped:Bool = false;
				while (i < source.length) {
					var ch:Int = StringTools.fastCodeAt(source, i);
					if (escaped) escaped = false;
					else if (ch == '\\'.code) escaped = true;
					else if (ch == '"'.code) break;
					i++;
				}
				var keyEnd:Int = i;
				i++;
				var next:Int = i;
				while (next < source.length && isJsonWhitespace(StringTools.fastCodeAt(source, next))) next++;
				if (next < source.length && StringTools.fastCodeAt(source, next) == ':'.code && objectKeys.length > 0) {
					var key:String = source.substr(keyStart, keyEnd - keyStart);
					pendingKeys[pendingKeys.length - 1] = key;
					var isChartNotes:Bool = key == "notes" &&
						(objectKeys.length == 1 || (objectKeys.length == 2 && objectKeys[1] == "song"));
					if (isChartNotes) {
						next++;
						while (next < source.length && isJsonWhitespace(StringTools.fastCodeAt(source, next))) next++;
						if (next < source.length && StringTools.fastCodeAt(source, next) == '['.code) {
							var close:Int = findArrayEnd(source, next);
							if (close >= 0) return [next, close];
						}
					}
				}
				continue;
			}
			if (current == '{'.code) {
				var childKey:String = null;
				if (pendingKeys.length > 0) {
					childKey = pendingKeys[pendingKeys.length - 1];
					pendingKeys[pendingKeys.length - 1] = null;
				}
				objectKeys.push(childKey);
				pendingKeys.push(null);
			}
			else if (current == '}'.code) {
				if (objectKeys.length > 0) objectKeys.pop();
				if (pendingKeys.length > 0) pendingKeys.pop();
			}
			i++;
		}
		return null;
	}

	static function findArrayEnd(source:String, open:Int):Int {
		var depth:Int = 0;
		var inString:Bool = false;
		var escaped:Bool = false;
		for (i in open...source.length) {
			var ch:Int = StringTools.fastCodeAt(source, i);
			if (inString) {
				if (escaped) escaped = false;
				else if (ch == '\\'.code) escaped = true;
				else if (ch == '"'.code) inString = false;
			}
			else if (ch == '"'.code) inString = true;
			else if (ch == '['.code) depth++;
			else if (ch == ']'.code) {
				depth--;
				if (depth == 0) return i;
				if (depth < 0) return -1;
			}
		}
		return -1;
	}

	static function findArrayItems(source:String, start:Int, end:Int):Array<Array<Int>> {
		var result:Array<Array<Int>> = [];
		var itemStart:Int = -1;
		var objectDepth:Int = 0;
		var arrayDepth:Int = 0;
		var inString:Bool = false;
		var escaped:Bool = false;
		var i:Int = start;
		while (i < end) {
			var ch:Int = StringTools.fastCodeAt(source, i);
			if (inString) {
				if (escaped) escaped = false;
				else if (ch == '\\'.code) escaped = true;
				else if (ch == '"'.code) inString = false;
			}
			else if (ch == '"'.code) {
				if (itemStart < 0) itemStart = i;
				inString = true;
			}
			else if (ch == '{'.code) {
				if (itemStart < 0) itemStart = i;
				objectDepth++;
			}
			else if (ch == '}'.code) objectDepth--;
			else if (ch == '['.code) {
				if (itemStart < 0) itemStart = i;
				arrayDepth++;
			}
			else if (ch == ']'.code) arrayDepth--;
			else if (ch == ','.code && objectDepth == 0 && arrayDepth == 0) {
				if (itemStart >= 0) {
					var itemEnd:Int = i;
					while (itemEnd > itemStart && isJsonWhitespace(StringTools.fastCodeAt(source, itemEnd - 1))) itemEnd--;
					if (itemEnd > itemStart) result.push([itemStart, itemEnd]);
				}
				itemStart = -1;
			}
			else if (itemStart < 0 && !isJsonWhitespace(ch)) itemStart = i;
			if (objectDepth < 0 || arrayDepth < 0) return [];
			i++;
		}
		if (itemStart >= 0) {
			var itemEnd:Int = end;
			while (itemEnd > itemStart && isJsonWhitespace(StringTools.fastCodeAt(source, itemEnd - 1))) itemEnd--;
			if (itemEnd > itemStart) result.push([itemStart, itemEnd]);
		}
		return result;
	}

	static function partitionItems(items:Array<Array<Int>>, count:Int):Array<Array<Int>> {
		var chunks:Array<Array<Int>> = [];
		var chunkStart:Int = items[0][0];
		var chunkEnd:Int = items[0][1];
		var chunkSize:Int = chunkEnd - chunkStart;
		var totalSize:Int = 0;
		for (item in items) totalSize += item[1] - item[0];
		var target:Float = totalSize / count;
		for (i in 1...items.length) {
			var remainingItems:Int = items.length - i;
			var remainingChunks:Int = count - chunks.length - 1;
			if (chunks.length < count - 1 && chunkSize >= target && remainingItems >= remainingChunks) {
				chunks.push([chunkStart, chunkEnd]);
				chunkStart = items[i][0];
				chunkSize = 0;
				var remainingSize:Int = 0;
				for (j in i...items.length) remainingSize += items[j][1] - items[j][0];
				target = remainingSize / (count - chunks.length);
			}
			chunkEnd = items[i][1];
			chunkSize += items[i][1] - items[i][0];
		}
		chunks.push([chunkStart, chunkEnd]);
		return chunks;
	}

	static function attachNotes(root:Dynamic, notes:Array<Dynamic>):Bool {
		if (root == null) return false;
		if (Reflect.hasField(root, "notes")) {
			Reflect.setField(root, "notes", notes);
			return true;
		}
		if (Reflect.hasField(root, "song")) {
			var wrapped:Dynamic = Reflect.field(root, "song");
			if (wrapped != null && Reflect.hasField(wrapped, "notes")) {
				Reflect.setField(wrapped, "notes", notes);
				return true;
			}
		}
		return false;
	}
	#end

	static inline function isJsonWhitespace(ch:Int):Bool {
		return ch == ' '.code || ch == '\r'.code || ch == '\n'.code || ch == '\t'.code;
	}

	function doParseArrayRange():Array<Dynamic> {
		var result:Array<Dynamic> = [];
		var first:Bool = true;
		while (true) {
			while (pos < limit && isJsonWhitespace(StringTools.fastCodeAt(str, pos))) pos++;
			if (pos >= limit) break;
			if (!first) {
				if (nextChar() != ','.code) throw "Expected comma between chart sections";
				while (pos < limit && isJsonWhitespace(StringTools.fastCodeAt(str, pos))) pos++;
				if (pos >= limit) throw "Unexpected end after chart section comma";
			}
			result.push(parseRec());
			first = false;
		}
		return result;
	}

	var prepareSkipMode:Bool = false;
	var skipMode:Bool = false;
	var skipDone:Bool = false;

	function doParse():Dynamic {
		var result = parseRec();
		showProgress(true);
		while (!StringTools.isEof(c = nextChar())) {
			switch (c) {
				case ' '.code, '\r'.code, '\n'.code, '\t'.code:
				// allow trailing whitespace
				default:
					invalidChar();
			}
		}
		if (showProgressOutput) Sys.print("\n");
		return result;
	}
	
	var c:Int = 0;
	var field:String = null;
	var comma:Null<Bool> = null;
	var save:Int = 0;

	var bracketMode:Int = 0; // 0, 1 = inside notes, 2 = exit notes
	var b_p:Vector<Null<Int>> = new Vector<Null<Int>>(4, null); // it's for "[", "]", "{", "}".
	var b_s:Vector<Null<Int>> = new Vector<Null<Int>>(4, null); // it's for "[", "]", "{", "}".
	final skipPattern:String = "[]{}";

	var objLayer:Int = -1;
	var obj:Array<Dynamic> = [];

	var arrLayer:Int = -1;
	var arr = [];

	var returnObject:Array<Dynamic> = [];

	function parseRec():Dynamic {
		while (true) {
			if(obj[objLayer + 1] != null) obj[objLayer + 1] == null;
			if(arr[arrLayer + 1] != null) arr[arrLayer + 1] == null;
			c = nextChar();
			if (skipMode) {
				showProgress();

				for (i in 0...b_s.length) {
					b_p[i] = b_s[i] ?? str.indexOf(skipPattern.charAt(i), pos - 1);
					b_s[i] = str.indexOf(skipPattern.charAt(i), pos);
					if (b_s[i] == -1) b_s[i] = null;
				}

				if (b_s[2] < b_s[3]) {
					bracketMode = 0; // "{" < "}"
					if (b_s[1] < b_s[2]) bracketMode = 2; // "]" < "{"
				}
				else if (b_s[2] == null || b_s[3] < b_s[2]) {
					bracketMode = 1; // found '{' && "}" < "{"
					if (b_s[2] == null) {
						if (b_p[3] < b_s[1]) bracketMode = 2; // old "}" < new "]"
					} 
				}
				
				if (b_s[1] != null && (b_s[2] != null || b_s[3] != null)) {
					switch (bracketMode) {
						case 0, 1:
							pos = FlxMath.minInt(b_s[2] ?? b_s[3] ?? pos, b_s[3] ?? b_s[2] ?? pos);
						case 2:
							pos = b_s[1] ?? pos;
					} // lmao
				} // else pos = FlxMath.maxInt(FlxMath.maxInt(FlxMath.maxInt(b_s[0] ?? pos, b_s[1] ?? pos), b_s[2] ?? pos), b_s[3] ?? pos);
				c = nextChar(); --pos;
				// trace(b_s[0].hex(8), b_s[1].hex(8), b_s[2].hex(8), b_s[3].hex(8), pos.hex(8), bracketMode, String.fromCharCode(c));
				
				if (bracketMode == 2) {
					prepareSkipMode = skipMode = false; ++pos; comma = true;
					#if debug trace('skipMode deactivated at $pos, $field'); #end
					skipDone = true;
				}
				
				if (pos > str.length) {
					prepareSkipMode = skipMode = false;
				} // emergency stop

				skipDone ? return [] : continue;
			}

			switch (c) {
				case ' '.code, '\r'.code, '\n'.code, '\t'.code:
				// loop
				case '{'.code:
					obj[++objLayer] = {};
					field = null;
					comma = null;
					while (true) {
						showProgress();
						c = nextChar();
						switch (c) {
							case ' '.code, '\r'.code, '\n'.code, '\t'.code:
							// loop
							case '}'.code:
								if (field != null || comma == false)
									invalidChar();
								comma = null;
								return obj[objLayer--];
							case ':'.code:
								if (field == null)
									invalidChar();
								Reflect.setField(obj[objLayer], field, parseRec());
								field = null;
								comma = true;
							case ','.code:
								if (comma) comma = false else invalidChar();
							case '"'.code:
								if (field != null || comma) invalidChar();
								field = parseString();
								// #if debug if (!skipMode) trace('field: $field'); #end
								if (skipNotes && field == "notes") prepareSkipMode = true;
							default:
								invalidChar();
						}
					}
				case '['.code:
					if (prepareSkipMode) {
						var chrode:Int = 0;
						
						do {
							chrode = nextChar();
							if (chrode == ']'.code) {
								if (comma == false) invalidChar();
								comma = null; prepareSkipMode = false;
								return [];
							}
						} while (chrode == ' '.code || chrode == '\r'.code || chrode == '\n'.code || chrode == '\t'.code);
						
						skipMode = true;
						#if debug trace('skipMode activated at $pos'); #end
						continue;
					}
					arr[++arrLayer] = [];
					comma = null;
					while (true) {
						showProgress();
						c = nextChar();
						switch (c) {
							case ' '.code, '\r'.code, '\n'.code, '\t'.code:
							// loop
							case ']'.code:
								if (comma == false) invalidChar();
								comma = null;
								return arr[arrLayer--];
							case ','.code:
								if (comma) comma = false else invalidChar();
							default:
								if (comma) invalidChar();
								pos--;
								arr[arrLayer].push(parseRec());
								comma = true;
						}
					}
				case 't'.code: // judge "true"
					save = pos;
					if (nextChar() != 'r'.code || nextChar() != 'u'.code || nextChar() != 'e'.code) {
						pos = save;
						invalidChar();
					}
					return true;
				case 'f'.code: // judge "false"
					save = pos;
					if (nextChar() != 'a'.code || nextChar() != 'l'.code || nextChar() != 's'.code || nextChar() != 'e'.code) {
						pos = save;
						invalidChar();
					}
					return false;
				case 'n'.code: // judge "null"
					save = pos;
					if (nextChar() != 'u'.code || nextChar() != 'l'.code || nextChar() != 'l'.code) {
						pos = save;
						invalidChar();
					}
					return null;
				case '"'.code:
					return parseString();
				case '0'.code, '1'.code, '2'.code, '3'.code, '4'.code, '5'.code, '6'.code, '7'.code, '8'.code, '9'.code, '-'.code:
					return parseNumber(c);
				default:
					if (StringTools.isEof(c)) return returnObject;
					invalidChar();
			}
		}
	}

	var progressTick:Int = 0;
	function showProgress(force:Bool = false) {
		// Sample occasionally to keep progress reporting cheap in very large charts.
		if (!force && ((++progressTick & 255) != 0)) return;
		var now:Float = Timer.stamp();
		if (force || now - time > 0.01) {
			var advanced:Int = pos - progressReportedPosition;
			if (advanced > 0) {
				SongJson.addLoadingBytes(advanced);
				progressReportedPosition = pos;
			}
			if (showProgressOutput) {
				if (ClientPrefs.data.numberFormat)
					Eseq.p(CoolUtil.formatMoney(pos) + "/" + CoolUtil.formatMoney(str.length));
				else
					Eseq.p(Std.string(pos) + "/" + Std.string(str.length));
			}
			time = now;
		}
	}

	var start:Int;
	var buf:StringBuf = null;
	var prev:Int;
	var uc:Int;
	function parseString() {
		start = pos;
		buf = null;
		#if target.unicode
		prev = -1;
		inline function cancelSurrogate() {
			// invalid high surrogate (not followed by low surrogate)
			buf.addChar(0xFFFD);
			prev = -1;
		}
		#end
		while (true) {
			c = nextChar();
			if (c == '"'.code)
				break;
			if (c == '\\'.code) {
				if (buf == null) {
					buf = new StringBuf();
				}
				buf.addSub(str, start, pos - start - 1);
				c = nextChar();
				#if target.unicode
				if (c != "u".code && prev != -1)
					cancelSurrogate();
				#end
				switch (c) {
					case "r".code:
						buf.addChar("\r".code);
					case "n".code:
						buf.addChar("\n".code);
					case "t".code:
						buf.addChar("\t".code);
					case "b".code:
						buf.addChar(8);
					case "f".code:
						buf.addChar(12);
					case "/".code, '\\'.code, '"'.code:
						buf.addChar(c);
					case 'u'.code:
						uc = Std.parseInt("0x" + str.substr(pos, 4));
						pos += 4;
						#if !target.unicode
						if (uc <= 0x7F)
							buf.addChar(uc);
						else if (uc <= 0x7FF) {
							buf.addChar(0xC0 | (uc >> 6));
							buf.addChar(0x80 | (uc & 63));
						} else if (uc <= 0xFFFF) {
							buf.addChar(0xE0 | (uc >> 12));
							buf.addChar(0x80 | ((uc >> 6) & 63));
							buf.addChar(0x80 | (uc & 63));
						} else {
							buf.addChar(0xF0 | (uc >> 18));
							buf.addChar(0x80 | ((uc >> 12) & 63));
							buf.addChar(0x80 | ((uc >> 6) & 63));
							buf.addChar(0x80 | (uc & 63));
						}
						#else
						if (prev != -1) {
							if (uc < 0xDC00 || uc > 0xDFFF)
								cancelSurrogate();
							else {
								buf.addChar(((prev - 0xD800) << 10) + (uc - 0xDC00) + 0x10000);
								prev = -1;
							}
						} else if (uc >= 0xD800 && uc <= 0xDBFF)
							prev = uc;
						else
							buf.addChar(uc);
						#end
					default:
						throw "Invalid escape sequence \\" + String.fromCharCode(c) + " at position 0x" + (pos - 1).hex(8) + ' (${pos - 1})';
				}
				start = pos;
			}
			#if !(target.unicode)
			// ensure utf8 chars are not cut
			else if (c >= 0x80) {
				pos++;
				if (c >= 0xFC)
					pos += 4;
				else if (c >= 0xF8)
					pos += 3;
				else if (c >= 0xF0)
					pos += 2;
				else if (c >= 0xE0)
					pos++;
			}
			#end
			else if (StringTools.isEof(c))
			throw "Unclosed string";
		}
		#if target.unicode
		if (prev != -1)
			cancelSurrogate();
		#end
		if (buf == null) {
			return str.substr(start, pos - start - 1);
		} else {
			buf.addSub(str, start, pos - start - 1);
			return buf.toString();
		}
	}
	
	var i:Int;
	inline function parseNumber(c:Int):Dynamic {
		start = pos - 1;
		// Fast path: scan the number directly from char codes instead of
		// substr + Std.parseFloat, which allocate a string per number. This is
		// the hottest path for large charts full of numeric note data
		// (an 880MB chart has ~150M numbers).
		var neg:Bool = false;
		if (c == '-'.code) { neg = true; c = nextChar(); }

		var val:Float = 0;
		var anyDigit:Bool = false;
		while (c >= '0'.code && c <= '9'.code) {
			val = val * 10 + (c - '0'.code);
			anyDigit = true;
			c = nextChar();
		}
		if (!anyDigit) invalidNumber(start);

		var isFloat:Bool = false;
		if (c == '.'.code) {
			isFloat = true;
			var div:Float = 10;
			c = nextChar();
			var frac:Bool = false;
			while (c >= '0'.code && c <= '9'.code) {
				val += (c - '0'.code) / div;
				div *= 10;
				frac = true;
				c = nextChar();
			}
			if (!frac) invalidNumber(start);
		}

		if (c == 'e'.code || c == 'E'.code) {
			c = nextChar();
			var expNeg:Bool = false;
			if (c == '+'.code) c = nextChar();
			else if (c == '-'.code) { expNeg = true; c = nextChar(); }
			var expVal:Int = 0;
			while (c >= '0'.code && c <= '9'.code) {
				expVal = expVal * 10 + (c - '0'.code);
				c = nextChar();
			}
			val *= Math.pow(10, expNeg ? -expVal : expVal);
		}

		pos--; // one char past the number was consumed
		if (neg) val = -val;
		if (!isFloat) {
			i = Std.int(val);
			return if (i == val) i else val;
		}
		return val;
	}

	inline function nextChar() {
		if (pos >= limit) return -1;
		return StringTools.fastCodeAt(str, pos++);
	}

	function invalidChar() {
		pos--; // rewind
		throw "Invalid char " + StringTools.fastCodeAt(str, pos) + " at position " + pos.hex();
	}

	function invalidNumber(start:Int) {
		throw "Invalid number at position " + start.hex() + ": " + str.substr(start, pos - start);
	}
}