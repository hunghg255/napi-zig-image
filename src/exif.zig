//! EXIF reader: a port of rexif 0.7 (MIT), which upstream uses, so the tag
//! names and the "more readable" values in `metadata(true).exif` are the
//! same strings - quirks included (rexif's number lists, for instance,
//! print their items without separators).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Entry = struct { name: []const u8, value: []const u8 };

pub const Exif = struct {
    /// In file order; a later entry with the same name wins (as when
    /// upstream collects them into a map).
    entries: []Entry,
    orientation: ?u16,

    /// The value of `name` (the last entry with it).
    pub fn get(self: Exif, name: []const u8) ?[]const u8 {
        var i = self.entries.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.entries[i].name, name)) return self.entries[i].value;
        }
        return null;
    }
};

const Format = enum(u16) { unknown = 0, u8 = 1, ascii = 2, u16 = 3, u32 = 4, urational = 5, i8 = 6, undefined = 7, i16 = 8, i32 = 9, irational = 10, f32 = 11, f64 = 12, _ };

fn formatSize(f: Format) usize {
    return switch (f) {
        .u16, .i16 => 2,
        .u32, .i32, .f32 => 4,
        .urational, .irational, .f64 => 8,
        else => 1,
    };
}

const Raw = struct {
    tag: u16,
    format: Format,
    count: u32,
    data: []const u8,
    le: bool,

    fn u16At(r: Raw, i: usize) u16 {
        return readInt(u16, r.le, r.data[i * 2 ..]);
    }
    fn u32At(r: Raw, i: usize) u32 {
        return readInt(u32, r.le, r.data[i * 4 ..]);
    }
    fn i32At(r: Raw, i: usize) i32 {
        return @bitCast(readInt(u32, r.le, r.data[i * 4 ..]));
    }
    fn urational(r: Raw, i: usize) [2]u32 {
        return .{ r.u32At(2 * i), r.u32At(2 * i + 1) };
    }
    fn irational(r: Raw, i: usize) [2]i32 {
        return .{ r.i32At(2 * i), r.i32At(2 * i + 1) };
    }
    fn uratValue(r: Raw, i: usize) f64 {
        const q = r.urational(i);
        return @as(f64, @floatFromInt(q[0])) / @as(f64, @floatFromInt(q[1]));
    }
    fn iratValue(r: Raw, i: usize) f64 {
        const q = r.irational(i);
        return @as(f64, @floatFromInt(q[0])) / @as(f64, @floatFromInt(q[1]));
    }
    /// The value parsed fine (rexif's `tag_value_new` returned Some).
    fn valid(r: Raw) bool {
        return switch (r.format) {
            .ascii, .undefined, .unknown, _ => true,
            else => r.data.len >= formatSize(r.format) * r.count,
        };
    }
    fn len(r: Raw) usize {
        return switch (r.format) {
            .ascii, .undefined, .unknown, _ => r.data.len,
            else => r.count,
        };
    }
    fn ascii(r: Raw) []const u8 {
        var d = r.data;
        while (d.len > 0 and d[d.len - 1] == 0) d = d[0 .. d.len - 1];
        return d;
    }
};

fn readInt(comptime T: type, le: bool, b: []const u8) T {
    return std.mem.readInt(T, b[0..@sizeOf(T)], if (le) .little else .big);
}

const Tag = enum {
    ImageDescription, Make, HostComputer, Model, Orientation, XResolution, YResolution, ResolutionUnit, Software, DateTime, WhitePoint, PrimaryChromaticities, YCbCrCoefficients, ReferenceBlackWhite, Copyright, ExifOffset, GPSOffset, ExposureTime, FNumber, ExposureProgram, SpectralSensitivity, SensitivityType, ISOSpeedRatings, OECF, ExifVersion, DateTimeOriginal, DateTimeDigitized, ShutterSpeedValue, ApertureValue, BrightnessValue, ExposureBiasValue, MaxApertureValue, SubjectDistance, MeteringMode, LightSource, Flash, FocalLength, SubjectArea, MakerNote, UserComment, FlashPixVersion, ColorSpace, RelatedSoundFile, FlashEnergy, FocalPlaneXResolution, FocalPlaneYResolution, FocalPlaneResolutionUnit, SubjectLocation, ExposureIndex, SensingMethod, FileSource, SceneType, CFAPattern, CustomRendered, ExposureMode, WhiteBalanceMode, DigitalZoomRatio, FocalLengthIn35mmFilm, SceneCaptureType, GainControl, Contrast, Saturation, Sharpness, LensSpecification, LensMake, LensModel, Gamma, DeviceSettingDescription, SubjectDistanceRange, ImageUniqueID, GPSVersionID, GPSLatitudeRef, GPSLatitude, GPSLongitudeRef, GPSLongitude, GPSAltitudeRef, GPSAltitude, GPSTimeStamp, GPSSatellites, GPSStatus, GPSMeasureMode, GPSDOP, GPSSpeedRef, GPSSpeed, GPSTrackRef, GPSTrack, GPSImgDirectionRef, GPSImgDirection, GPSMapDatum, GPSDestLatitudeRef, GPSDestLatitude, GPSDestLongitudeRef, GPSDestLongitude, GPSDestBearingRef, GPSDestBearing, GPSDestDistanceRef, GPSDestDistance, GPSProcessingMethod, GPSAreaInformation, GPSDateStamp, GPSDifferential, Unknown,

    fn name(t: Tag) []const u8 {
        return switch (t) {
            .ImageDescription => "Image Description",
            .Make => "Manufacturer",
            .HostComputer => "Host computer",
            .Model => "Model",
            .Orientation => "Orientation",
            .XResolution => "X Resolution",
            .YResolution => "Y Resolution",
            .ResolutionUnit => "Resolution Unit",
            .Software => "Software",
            .DateTime => "Image date",
            .WhitePoint => "White Point",
            .PrimaryChromaticities => "Primary Chromaticities",
            .YCbCrCoefficients => "YCbCr Coefficients",
            .ReferenceBlackWhite => "Reference Black/White",
            .Copyright => "Copyright",
            .ExifOffset => "This image has an Exif SubIFD",
            .GPSOffset => "This image has a GPS SubIFD",
            .ExposureTime => "Exposure time",
            .SensitivityType => "Sensitivity type",
            .FNumber => "Aperture",
            .ExposureProgram => "Exposure program",
            .SpectralSensitivity => "Spectral sensitivity",
            .ISOSpeedRatings => "ISO speed ratings",
            .OECF => "OECF",
            .ExifVersion => "Exif version",
            .DateTimeOriginal => "Date of original image",
            .DateTimeDigitized => "Date of image digitalization",
            .ShutterSpeedValue => "Shutter speed",
            .ApertureValue => "Aperture value",
            .BrightnessValue => "Brightness value",
            .ExposureBiasValue => "Exposure bias value",
            .MaxApertureValue => "Maximum aperture value",
            .SubjectDistance => "Subject distance",
            .MeteringMode => "Meteting mode",
            .LightSource => "Light source",
            .Flash => "Flash",
            .FocalLength => "Focal length",
            .SubjectArea => "Subject area",
            .MakerNote => "Maker note",
            .UserComment => "User comment",
            .FlashPixVersion => "Flashpix version",
            .ColorSpace => "Color space",
            .FlashEnergy => "Flash energy",
            .RelatedSoundFile => "Related sound file",
            .FocalPlaneXResolution => "Focal plane X resolution",
            .FocalPlaneYResolution => "Focal plane Y resolution",
            .FocalPlaneResolutionUnit => "Focal plane resolution unit",
            .SubjectLocation => "Subject location",
            .ExposureIndex => "Exposure index",
            .SensingMethod => "Sensing method",
            .FileSource => "File source",
            .SceneType => "Scene type",
            .CFAPattern => "CFA Pattern",
            .CustomRendered => "Custom rendered",
            .ExposureMode => "Exposure mode",
            .WhiteBalanceMode => "White balance mode",
            .DigitalZoomRatio => "Digital zoom ratio",
            .FocalLengthIn35mmFilm => "Equivalent focal length in 35mm",
            .SceneCaptureType => "Scene capture type",
            .GainControl => "Gain control",
            .Contrast => "Contrast",
            .Saturation => "Saturation",
            .Sharpness => "Sharpness",
            .LensSpecification => "Lens specification",
            .LensMake => "Lens manufacturer",
            .LensModel => "Lens model",
            .Gamma => "Gamma",
            .DeviceSettingDescription => "Device setting description",
            .SubjectDistanceRange => "Subject distance range",
            .ImageUniqueID => "Image unique ID",
            .GPSVersionID => "GPS version ID",
            .GPSLatitudeRef => "GPS latitude ref",
            .GPSLatitude => "GPS latitude",
            .GPSLongitudeRef => "GPS longitude ref",
            .GPSLongitude => "GPS longitude",
            .GPSAltitudeRef => "GPS altitude ref",
            .GPSAltitude => "GPS altitude",
            .GPSTimeStamp => "GPS timestamp",
            .GPSSatellites => "GPS satellites",
            .GPSStatus => "GPS status",
            .GPSMeasureMode => "GPS measure mode",
            .GPSDOP => "GPS Data Degree of Precision (DOP)",
            .GPSSpeedRef => "GPS speed ref",
            .GPSSpeed => "GPS speed",
            .GPSTrackRef => "GPS track ref",
            .GPSTrack => "GPS track",
            .GPSImgDirectionRef => "GPS image direction ref",
            .GPSImgDirection => "GPS image direction",
            .GPSMapDatum => "GPS map datum",
            .GPSDestLatitudeRef => "GPS destination latitude ref",
            .GPSDestLatitude => "GPS destination latitude",
            .GPSDestLongitudeRef => "GPS destination longitude ref",
            .GPSDestLongitude => "GPS destination longitude",
            .GPSDestBearingRef => "GPS destination bearing ref",
            .GPSDestBearing => "GPS destination bearing",
            .GPSDestDistanceRef => "GPS destination distance ref",
            .GPSDestDistance => "GPS destination distance",
            .GPSProcessingMethod => "GPS processing method",
            .GPSAreaInformation => "GPS area information",
            .GPSDateStamp => "GPS date stamp",
            .GPSDifferential => "GPS differential",
            .Unknown => "Unknown to this library, or manufacturer-specific",
        };
    }
};

const Readable = enum { strpass, orientation, rational_value, rational_values, resolution_unit, exposure_time, f_number, exposure_program, sensitivity_type, iso_speeds, undefined_as_blob, undefined_as_ascii, undefined_as_u8, undefined_as_encoded_string, apex_tv, apex_av, apex_brightness, apex_ev, meters, metering_mode, light_source, flash, focal_length, focal_length_35, subject_area, subject_location, color_space, flash_energy, sensing_method, file_source, scene_type, custom_rendered, exposure_mode, white_balance_mode, scene_capture_type, gain_control, contrast, saturation, sharpness, lens_spec, subject_distance_range, dms, gps_alt_ref, gpstimestamp, gpsstatus, gpsmeasuremode, gpsspeedref, gpsspeed, gpsbearingref, gpsbearing, gpsdestdistanceref, gpsdestdistance, gpsdiff, unknown };

fn lookup(id: u16) struct { Tag, Readable } {
    return switch (id) {
        0x010e => .{ .ImageDescription, .strpass },
        0x010f => .{ .Make, .strpass },
        0x013c => .{ .HostComputer, .strpass },
        0x0110 => .{ .Model, .strpass },
        0x0112 => .{ .Orientation, .orientation },
        0x011a => .{ .XResolution, .rational_value },
        0x011b => .{ .YResolution, .rational_value },
        0x0128 => .{ .ResolutionUnit, .resolution_unit },
        0x0131 => .{ .Software, .strpass },
        0x0132 => .{ .DateTime, .strpass },
        0x013e => .{ .WhitePoint, .rational_values },
        0x013f => .{ .PrimaryChromaticities, .rational_values },
        0x0211 => .{ .YCbCrCoefficients, .rational_values },
        0x0214 => .{ .ReferenceBlackWhite, .rational_values },
        0x8298 => .{ .Copyright, .strpass },
        0x8769 => .{ .ExifOffset, .strpass },
        0x8825 => .{ .GPSOffset, .strpass },
        0x829a => .{ .ExposureTime, .exposure_time },
        0x829d => .{ .FNumber, .f_number },
        0x8822 => .{ .ExposureProgram, .exposure_program },
        0x8824 => .{ .SpectralSensitivity, .strpass },
        0x8830 => .{ .SensitivityType, .sensitivity_type },
        0x8827 => .{ .ISOSpeedRatings, .iso_speeds },
        0x8828 => .{ .OECF, .undefined_as_blob },
        0x9000 => .{ .ExifVersion, .undefined_as_ascii },
        0x9003 => .{ .DateTimeOriginal, .strpass },
        0x9004 => .{ .DateTimeDigitized, .strpass },
        0x9201 => .{ .ShutterSpeedValue, .apex_tv },
        0x9202 => .{ .ApertureValue, .apex_av },
        0x9203 => .{ .BrightnessValue, .apex_brightness },
        0x9204 => .{ .ExposureBiasValue, .apex_ev },
        0x9205 => .{ .MaxApertureValue, .apex_av },
        0x9206 => .{ .SubjectDistance, .meters },
        0x9207 => .{ .MeteringMode, .metering_mode },
        0x9208 => .{ .LightSource, .light_source },
        0x9209 => .{ .Flash, .flash },
        0x920a => .{ .FocalLength, .focal_length },
        0x9214 => .{ .SubjectArea, .subject_area },
        0x927c => .{ .MakerNote, .undefined_as_blob },
        0x9286 => .{ .UserComment, .undefined_as_encoded_string },
        0xa000 => .{ .FlashPixVersion, .undefined_as_ascii },
        0xa001 => .{ .ColorSpace, .color_space },
        0xa004 => .{ .RelatedSoundFile, .strpass },
        0xa20b => .{ .FlashEnergy, .flash_energy },
        0xa20e => .{ .FocalPlaneXResolution, .rational_value },
        0xa20f => .{ .FocalPlaneYResolution, .rational_value },
        0xa210 => .{ .FocalPlaneResolutionUnit, .resolution_unit },
        0xa214 => .{ .SubjectLocation, .subject_location },
        0xa215 => .{ .ExposureIndex, .rational_value },
        0xa217 => .{ .SensingMethod, .sensing_method },
        0xa300 => .{ .FileSource, .file_source },
        0xa301 => .{ .SceneType, .scene_type },
        0xa302 => .{ .CFAPattern, .undefined_as_u8 },
        0xa401 => .{ .CustomRendered, .custom_rendered },
        0xa402 => .{ .ExposureMode, .exposure_mode },
        0xa403 => .{ .WhiteBalanceMode, .white_balance_mode },
        0xa404 => .{ .DigitalZoomRatio, .rational_value },
        0xa405 => .{ .FocalLengthIn35mmFilm, .focal_length_35 },
        0xa406 => .{ .SceneCaptureType, .scene_capture_type },
        0xa407 => .{ .GainControl, .gain_control },
        0xa408 => .{ .Contrast, .contrast },
        0xa409 => .{ .Saturation, .saturation },
        0xa40a => .{ .Sharpness, .sharpness },
        0xa432 => .{ .LensSpecification, .lens_spec },
        0xa433 => .{ .LensMake, .strpass },
        0xa434 => .{ .LensModel, .strpass },
        0xa500 => .{ .Gamma, .rational_value },
        0xa40b => .{ .DeviceSettingDescription, .undefined_as_blob },
        0xa40c => .{ .SubjectDistanceRange, .subject_distance_range },
        0xa420 => .{ .ImageUniqueID, .strpass },
        0x0 => .{ .GPSVersionID, .strpass },
        0x1 => .{ .GPSLatitudeRef, .strpass },
        0x2 => .{ .GPSLatitude, .dms },
        0x3 => .{ .GPSLongitudeRef, .strpass },
        0x4 => .{ .GPSLongitude, .dms },
        0x5 => .{ .GPSAltitudeRef, .gps_alt_ref },
        0x6 => .{ .GPSAltitude, .meters },
        0x7 => .{ .GPSTimeStamp, .gpstimestamp },
        0x8 => .{ .GPSSatellites, .strpass },
        0x9 => .{ .GPSStatus, .gpsstatus },
        0xa => .{ .GPSMeasureMode, .gpsmeasuremode },
        0xb => .{ .GPSDOP, .rational_value },
        0xc => .{ .GPSSpeedRef, .gpsspeedref },
        0xd => .{ .GPSSpeed, .gpsspeed },
        0xe => .{ .GPSTrackRef, .gpsbearingref },
        0xf => .{ .GPSTrack, .gpsbearing },
        0x10 => .{ .GPSImgDirectionRef, .gpsbearingref },
        0x11 => .{ .GPSImgDirection, .gpsbearing },
        0x12 => .{ .GPSMapDatum, .strpass },
        0x13 => .{ .GPSDestLatitudeRef, .strpass },
        0x14 => .{ .GPSDestLatitude, .dms },
        0x15 => .{ .GPSDestLongitudeRef, .strpass },
        0x16 => .{ .GPSDestLongitude, .dms },
        0x17 => .{ .GPSDestBearingRef, .gpsbearingref },
        0x18 => .{ .GPSDestBearing, .gpsbearing },
        0x19 => .{ .GPSDestDistanceRef, .gpsdestdistanceref },
        0x1a => .{ .GPSDestDistance, .gpsdestdistance },
        0x1b => .{ .GPSProcessingMethod, .undefined_as_encoded_string },
        0x1c => .{ .GPSAreaInformation, .undefined_as_encoded_string },
        0x1d => .{ .GPSDateStamp, .strpass },
        0x1e => .{ .GPSDifferential, .gpsdiff },
        else => .{ .Unknown, .unknown },
    };
}

// --- value formatting ---------------------------------------------------------

const Writer = struct {
    list: std.ArrayList(u8) = .empty,
    gpa: Allocator,

    fn print(w: *Writer, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try w.list.print(w.gpa, fmt, args);
    }
    fn str(w: *Writer, s: []const u8) Allocator.Error!void {
        try w.list.appendSlice(w.gpa, s);
    }
    /// Rust's `{}` for f64: the shortest round-trip decimal, never an
    /// exponent; "NaN" / "inf".
    fn float(w: *Writer, v: f64) Allocator.Error!void {
        if (std.math.isNan(v)) return w.str("NaN");
        if (std.math.isInf(v)) return w.str(if (v > 0) "inf" else "-inf");
        try w.print("{d}", .{v});
    }
    /// Rust's `{:.N}` for f64.
    fn fixed(w: *Writer, v: f64, comptime prec: usize) Allocator.Error!void {
        if (std.math.isNan(v)) return w.str("NaN");
        if (std.math.isInf(v)) return w.str(if (v > 0) "inf" else "-inf");
        try w.print("{d:." ++ std.fmt.comptimePrint("{d}", .{prec}) ++ "}", .{v});
    }
};

/// rexif's `NumArray` Display: every item, with no separator between them
/// (a long-standing rexif bug kept for identical output).
fn numArray(w: *Writer, r: Raw) Allocator.Error!void {
    switch (r.format) {
        .u16 => for (0..r.count) |i| try w.print("{d}", .{r.u16At(i)}),
        .i16 => for (0..r.count) |i| try w.print("{d}", .{@as(i16, @bitCast(r.u16At(i)))}),
        .u32 => for (0..r.count) |i| try w.print("{d}", .{r.u32At(i)}),
        .i32 => for (0..r.count) |i| try w.print("{d}", .{r.i32At(i)}),
        .i8 => for (r.data[0..r.count]) |b| try w.print("{d}", .{@as(i8, @bitCast(b))}),
        .f32 => for (0..r.count) |i| try w.float(@as(f32, @bitCast(readInt(u32, true, r.data[i * 4 ..])))),
        .f64 => for (0..r.count) |i| try w.float(@as(f64, @bitCast(readInt(u64, true, r.data[i * 8 ..])))),
        .urational => for (0..r.count) |i| {
            const q = r.urational(i);
            try w.print("{d}/{d}", .{ q[0], q[1] });
        },
        .irational => for (0..r.count) |i| {
            const q = r.irational(i);
            try w.print("{d}/{d}", .{ q[0], q[1] });
        },
        else => for (r.data) |b| try w.print("{d}", .{b}),
    }
}

/// `TagValue`'s Display.
fn display(w: *Writer, r: Raw) Allocator.Error!void {
    if (!r.valid()) {
        try w.str("<invalid ");
        for (r.data) |b| try w.print("{d}", .{b});
        return w.str(">");
    }
    switch (r.format) {
        .ascii => try w.str(r.ascii()),
        .unknown, _ => {
            try w.str("<unknown ");
            for (r.data) |b| try w.print("{d}", .{b});
            try w.str(">");
        },
        else => try numArray(w, r),
    }
}

fn enumText(w: *Writer, r: Raw, comptime table: anytype) Allocator.Error!bool {
    if (r.format != .u16 or !r.valid() or r.count == 0) return false;
    const n = r.u16At(0);
    inline for (table) |entry| {
        if (n == entry[0]) {
            try w.str(entry[1]);
            return true;
        }
    }
    try w.print("Unknown ({x:0>4}={d})", .{ r.tag, n });
    return true;
}

fn asciiIs(r: Raw, s: []const u8) bool {
    return std.mem.eql(u8, r.ascii(), s);
}

/// Writes the "more readable" value; false when rexif's function returns
/// None (the value is then "").
fn readable(w: *Writer, kind: Readable, r: Raw) Allocator.Error!bool {
    const ok = r.valid();
    const first_ur = ok and r.format == .urational and r.count >= 1;
    const first_ir = ok and r.format == .irational and r.count >= 1;
    switch (kind) {
        .strpass => {
            try display(w, r);
            return true;
        },
        .unknown => {
            try w.print("[tag={x:0>4}] ", .{r.tag});
            try display(w, r);
            return true;
        },
        .orientation => return enumText(w, r, .{ .{ 1, "Straight" }, .{ 3, "Upside down" }, .{ 6, "Rotated to left" }, .{ 8, "Rotated to right" }, .{ 9, "Undefined" } }),
        .resolution_unit => return enumText(w, r, .{ .{ 1, "Unitless" }, .{ 2, "in" }, .{ 3, "cm" } }),
        .sensitivity_type => return enumText(w, r, .{
            .{ 0, "Unknown" },
            .{ 1, "Standard output sensitivity (SOS)" },
            .{ 2, "Recommended exposure index (REI)" },
            .{ 3, "ISO speed" },
            .{ 4, "Standard output sensitivity (SOS) and recommended exposure index (REI)" },
            .{ 5, "Standard output sensitivity (SOS) and ISO speed" },
            .{ 6, "Recommended exposure index (REI) and ISO speed" },
            .{ 7, "Standard output sensitivity (SOS) and recommended exposure index (REI) and ISO speed" },
        }),
        .exposure_program => return enumText(w, r, .{ .{ 1, "Manual control" }, .{ 2, "Program control" }, .{ 3, "Aperture priority" }, .{ 4, "Shutter priority" }, .{ 5, "Program creative (slow program)" }, .{ 6, "Program creative (high-speed program)" }, .{ 7, "Portrait mode" }, .{ 8, "Landscape mode" } }),
        .metering_mode => return enumText(w, r, .{ .{ 0, "Unknown" }, .{ 1, "Average" }, .{ 2, "Center-weighted average" }, .{ 3, "Spot" }, .{ 4, "Multi-spot" }, .{ 5, "Pattern" }, .{ 6, "Partial" }, .{ 255, "Other" } }),
        .light_source => return enumText(w, r, .{ .{ 0, "Unknown" }, .{ 1, "Daylight" }, .{ 2, "Fluorescent" }, .{ 3, "Tungsten" }, .{ 4, "Flash" }, .{ 9, "Fine weather" }, .{ 10, "Cloudy weather" }, .{ 11, "Shade" }, .{ 12, "Daylight fluorescent (D)" }, .{ 13, "Day white fluorescent (N)" }, .{ 14, "Cool white fluorescent (W)" }, .{ 15, "White fluorescent (WW)" }, .{ 17, "Standard light A" }, .{ 18, "Standard light B" }, .{ 19, "Standard light C" }, .{ 20, "D55" }, .{ 21, "D65" }, .{ 22, "D75" }, .{ 23, "D50" }, .{ 24, "ISO studio tungsten" }, .{ 255, "Other" } }),
        .color_space => return enumText(w, r, .{ .{ 1, "sRGB" }, .{ 65535, "Uncalibrated" } }),
        .sharpness, .contrast => return enumText(w, r, .{ .{ 0, "Normal" }, .{ 1, "Soft" }, .{ 2, "Hard" } }),
        .saturation => return enumText(w, r, .{ .{ 0, "Normal" }, .{ 1, "Low" }, .{ 2, "High" } }),
        .gain_control => return enumText(w, r, .{ .{ 0, "None" }, .{ 1, "Low gain up" }, .{ 2, "High gain up" }, .{ 3, "Low gain down" }, .{ 4, "High gain down" } }),
        .exposure_mode => return enumText(w, r, .{ .{ 0, "Auto exposure" }, .{ 1, "Manual exposure" }, .{ 2, "Auto bracket" } }),
        .scene_capture_type => return enumText(w, r, .{ .{ 0, "Standard" }, .{ 1, "Landscape" }, .{ 2, "Portrait" }, .{ 3, "Night scene" } }),
        .white_balance_mode => return enumText(w, r, .{ .{ 0, "Auto" }, .{ 1, "Manual" } }),
        .sensing_method => return enumText(w, r, .{ .{ 1, "Not defined" }, .{ 2, "One-chip color area sensor" }, .{ 3, "Two-chip color area sensor" }, .{ 4, "Three-chip color area sensor" }, .{ 5, "Color sequential area sensor" }, .{ 7, "Trilinear sensor" }, .{ 8, "Color sequential linear sensor" } }),
        .custom_rendered => return enumText(w, r, .{ .{ 0, "Normal" }, .{ 1, "Custom" } }),
        .subject_distance_range => return enumText(w, r, .{ .{ 0, "Unknown" }, .{ 1, "Macro" }, .{ 2, "Close view" }, .{ 3, "Distant view" } }),
        .gpsdiff => return enumText(w, r, .{ .{ 0, "Measurement without differential correction" }, .{ 1, "Differential correction applied" } }),
        .rational_value => {
            if (first_ur) try w.float(r.uratValue(0)) else if (first_ir) try w.float(r.iratValue(0)) else return false;
            return true;
        },
        .rational_values => {
            if (!(ok and r.format == .urational)) return false;
            for (0..r.count) |i| try w.float(r.uratValue(i));
            return true;
        },
        .exposure_time => {
            if (!first_ur) return false;
            const q = r.urational(0);
            const v = r.uratValue(0);
            if (q[0] == 1 and q[1] > 1) {
                try w.print("{d}/{d} s", .{ q[0], q[1] });
            } else if (v < 0.1) {
                try w.str("1/");
                try w.fixed(1.0 / v, 0);
                try w.str(" s");
            } else if (v < 1.0) {
                try w.str("1/");
                try w.fixed(1.0 / v, 1);
                try w.str(" s");
            } else {
                try w.fixed(v, 1);
                try w.str(" s");
            }
            return true;
        },
        .f_number => {
            if (!first_ur) return false;
            try w.str("f/");
            try w.fixed(r.uratValue(0), 1);
            return true;
        },
        .focal_length => {
            if (!first_ur) return false;
            try w.float(r.uratValue(0));
            try w.str(" mm");
            return true;
        },
        .focal_length_35 => {
            if (!(ok and r.format == .u16 and r.count >= 1)) return false;
            try w.print("{d} mm", .{r.u16At(0)});
            return true;
        },
        .meters => {
            if (!first_ur) return false;
            try w.fixed(r.uratValue(0), 1);
            try w.str(" m");
            return true;
        },
        .iso_speeds => {
            if (!(ok and r.format == .u16)) return false;
            if (r.count == 1) {
                try w.print("ISO {d}", .{r.u16At(0)});
            } else if (r.count == 2 or r.count == 3) {
                try w.print("ISO {d} latitude {d}", .{ r.u16At(0), r.u16At(1) });
            } else {
                try w.str("Unknown (");
                try numArray(w, r);
                try w.str(")");
            }
            return true;
        },
        .dms => {
            if (!(ok and r.format == .urational and r.count >= 3)) return false;
            const deg = r.urational(0);
            const min = r.urational(1);
            if (deg[1] == 1 and min[1] == 1) {
                try w.float(r.uratValue(0));
                try w.str("°");
                try w.float(r.uratValue(1));
                try w.str("'");
                try w.fixed(r.uratValue(2), 2);
                try w.str("\"");
            } else if (deg[1] == 1) {
                try w.float(r.uratValue(0));
                try w.str("°");
                try w.fixed(r.uratValue(1) + r.uratValue(2) / 60.0, 4);
                try w.str("'");
            } else {
                try w.fixed(r.uratValue(0) + r.uratValue(1) / 60.0 + r.uratValue(2) / 3600.0, 7);
                try w.str("°");
            }
            return true;
        },
        .gps_alt_ref => {
            if (!(ok and r.format == .u8 and r.count >= 1 and r.data.len >= 1)) return false;
            switch (r.data[0]) {
                0 => try w.str("Above sea level"),
                1 => try w.str("Below sea level"),
                else => |n| try w.print("Unknown, assumed below sea level ({d})", .{n}),
            }
            return true;
        },
        .gpsdestdistanceref, .gpsspeedref, .gpsbearingref, .gpsstatus, .gpsmeasuremode => {
            if (!(ok and r.format == .ascii)) return false;
            const pairs: []const [2][]const u8 = switch (kind) {
                .gpsdestdistanceref => &.{ .{ "N", "kn" }, .{ "K", "km" }, .{ "M", "mi" } },
                .gpsspeedref => &.{ .{ "N", "kn" }, .{ "K", "km/h" }, .{ "M", "mi/h" } },
                .gpsbearingref => &.{ .{ "T", "True bearing" }, .{ "M", "Magnetic bearing" } },
                .gpsstatus => &.{ .{ "A", "Measurement in progress" }, .{ "V", "Measurement is interoperability" } },
                else => &.{ .{ "2", "2-dimension" }, .{ "3", "3-dimension" } },
            };
            for (pairs) |p| if (asciiIs(r, p[0])) {
                try w.str(p[1]);
                return true;
            };
            try w.print("Unknown ({s})", .{r.ascii()});
            return true;
        },
        .gpsdestdistance => {
            if (!first_ur) return false;
            try w.fixed(r.uratValue(0), 3);
            return true;
        },
        .gpsspeed => {
            if (!first_ur) return false;
            try w.fixed(r.uratValue(0), 1);
            return true;
        },
        .gpsbearing => {
            if (!first_ur) return false;
            try w.fixed(r.uratValue(0), 2);
            try w.str("°");
            return true;
        },
        .gpstimestamp => {
            if (!(ok and r.format == .urational and r.count >= 3)) return false;
            try w.print("{d:0>2.0}:{d:0>2.0}:{d:0>4.1} UTC", .{ r.uratValue(0), r.uratValue(1), r.uratValue(2) });
            return true;
        },
        .undefined_as_ascii => {
            if (r.format != .undefined) return false;
            try w.str(r.data);
            return true;
        },
        .undefined_as_u8 => {
            if (r.format != .undefined) return false;
            try numArray(w, r);
            return true;
        },
        .undefined_as_blob => {
            if (r.format != .undefined) return false;
            try w.print("Blob of {d} bytes", .{r.data.len});
            return true;
        },
        .undefined_as_encoded_string => {
            if (r.format != .undefined) return false;
            const v = r.data;
            if (v.len < 8) {
                try w.str("String w/ truncated preamble ");
                try numArray(w, r);
            } else if (std.mem.eql(u8, v[0..8], "ASCII\x00\x00\x00")) {
                try w.str(v[8..]);
            } else if (std.mem.eql(u8, v[0..8], "JIS\x00\x00\x00\x00\x00")) {
                try w.str("JIS string ");
                for (v[8..]) |b| try w.print("{d}", .{b});
            } else if (std.mem.eql(u8, v[0..8], "UNICODE\x00")) {
                const units = (v.len - 8) / 2;
                var i: usize = 0;
                while (i < units) : (i += 1) {
                    var cp: u21 = readInt(u16, r.le, v[8 + i * 2 ..]);
                    if (cp >= 0xd800 and cp < 0xdc00 and i + 1 < units) {
                        const lo = readInt(u16, r.le, v[8 + (i + 1) * 2 ..]);
                        if (lo >= 0xdc00 and lo < 0xe000) {
                            cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
                            i += 1;
                        }
                    }
                    if (cp >= 0xd800 and cp < 0xe000) cp = 0xfffd;
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                    try w.str(buf[0..n]);
                }
            } else {
                try w.str("String w/ undefined encoding ");
                try numArray(w, r);
            }
            return true;
        },
        .apex_tv => {
            if (!first_ir) return false;
            try w.fixed(r.iratValue(0), 1);
            try w.str(" Tv APEX");
            return true;
        },
        .apex_av => {
            if (!first_ur) return false;
            try w.fixed(r.uratValue(0), 1);
            try w.str(" Av APEX");
            return true;
        },
        .apex_brightness => {
            if (!first_ir) return false;
            if (r.irational(0)[0] == -1) {
                try w.str("Unknown");
            } else {
                try w.fixed(r.iratValue(0), 1);
                try w.str(" APEX");
            }
            return true;
        },
        .apex_ev => {
            if (!first_ir) return false;
            try w.fixed(r.iratValue(0), 2);
            try w.str(" EV APEX");
            return true;
        },
        .file_source => {
            if (r.format != .undefined) return false;
            try w.str(if (r.data.len > 0 and r.data[0] == 3) "DSC" else "Unknown");
            return true;
        },
        .flash_energy => {
            if (!first_ur) return false;
            try w.float(r.uratValue(0));
            try w.str(" BCPS");
            return true;
        },
        .flash => {
            if (!(ok and r.format == .u16 and r.count >= 1)) return false;
            const n = r.u16At(0);
            if (n & (1 << 5) != 0) {
                try w.str("Does not have a flash.");
                return true;
            }
            var b0: []const u8 = "Did not fire. ";
            var b12: []const u8 = "";
            var b34: []const u8 = "";
            var b6: []const u8 = "";
            if (n & 1 != 0) {
                b0 = "Fired. ";
                b6 = if (n & (1 << 6) != 0) "Redeye reduction. " else "No redeye reduction. ";
                const m = (n >> 1) & 3;
                if (m == 2) b12 = "Strobe ret not detected. " else if (m == 3) b12 = "Strobe ret detected. ";
            }
            const m = (n >> 3) & 3;
            if (m == 1) b34 = "Forced fire. " else if (m == 2) b34 = "Forced suppresion. " else if (m == 3) b12 = "Auto mode. ";
            try w.print("{s}{s}{s}{s}", .{ b0, b12, b34, b6 });
            return true;
        },
        .subject_area => {
            if (!(ok and r.format == .u16)) return false;
            switch (r.count) {
                2 => try w.print("at pixel {d},{d}", .{ r.u16At(0), r.u16At(1) }),
                3 => try w.print("at center {d},{d} radius {d}", .{ r.u16At(0), r.u16At(1), r.u16At(2) }),
                4 => try w.print("at rectangle {d},{d} width {d} height {d}", .{ r.u16At(0), r.u16At(1), r.u16At(2), r.u16At(3) }),
                else => {
                    try w.str("Unknown (");
                    try numArray(w, r);
                    try w.str(") ");
                },
            }
            return true;
        },
        .subject_location => {
            if (!(ok and r.format == .u16 and r.count >= 2)) return false;
            try w.print("at pixel {d},{d}", .{ r.u16At(0), r.u16At(1) });
            return true;
        },
        .scene_type => {
            if (r.format != .undefined or r.data.len == 0) return false;
            if (r.data[0] == 1) try w.str("Directly photographed image") else try w.print("Unknown ({x:0>4}={d})", .{ r.tag, r.data[0] });
            return true;
        },
        .lens_spec => {
            if (!(ok and r.format == .urational and r.count >= 4)) return false;
            const f0 = r.uratValue(0);
            const f1 = r.uratValue(1);
            const a0 = r.uratValue(2);
            const a1 = r.uratValue(3);
            const same = std.mem.eql(u32, &r.urational(0), &r.urational(1));
            try w.float(f0);
            if (!same) {
                try w.str("-");
                try w.float(f1);
            }
            try w.str(" mm f/");
            if (same) {
                if (std.math.isFinite(a0)) try w.fixed(a0, 1) else try w.str("unknown");
            } else if (std.math.isFinite(a0) and std.math.isFinite(a1)) {
                try w.fixed(a0, 1);
                try w.str("-");
                try w.fixed(a1, 1);
            } else try w.str("unknown");
            return true;
        },
    }
}

// --- parsing ------------------------------------------------------------------

const Parsed = struct {
    tag: Tag,
    raw: Raw,
    value: std.ArrayList(u8),
};

/// Parses the EXIF of a JPEG or TIFF file. Null when there is none or it
/// cannot be read (rexif returned an error). Strings are allocated with
/// `gpa` (use an arena).
pub fn parse(gpa: Allocator, buf: []const u8) Allocator.Error!?Exif {
    const tiff = findTiff(buf) orelse return null;
    if (tiff.len < 8) return null;
    const le = if (std.mem.eql(u8, tiff[0..4], "II\x2a\x00")) true else if (std.mem.eql(u8, tiff[0..4], "MM\x00\x2a")) false else return null;
    const ifd0: usize = readInt(u32, le, tiff[4..8]);

    var list: std.ArrayList(Parsed) = .empty;
    if (!try parseIfd(gpa, &list, tiff, ifd0, le)) return null;
    // Sub-IFDs listed in IFD0 (rexif re-reads IFD0 with its next-IFD
    // offset, so a truncated one fails here).
    if (ifd0 + 2 > tiff.len) return null;
    const count = readInt(u16, le, tiff[ifd0..]);
    if (ifd0 + 2 + @as(usize, count) * 12 + 4 > tiff.len) return null;
    for (0..count) |i| {
        const e = tiff[ifd0 + 2 + i * 12 ..];
        const tag = readInt(u16, le, e);
        if (tag != 0x8769 and tag != 0x8825) continue;
        const off: usize = readInt(u32, le, e[8..]);
        if (tiff.len < off) return null;
        if (!try parseIfd(gpa, &list, tiff, off, le)) return null;
    }

    // rexif's post-processing (units appended from sibling tags).
    const items = list.items;
    for (items, 0..) |*entry, n| {
        const other: ?Tag = switch (entry.tag) {
            .XResolution, .YResolution => .ResolutionUnit,
            .FocalPlaneXResolution, .FocalPlaneYResolution => .FocalPlaneResolutionUnit,
            .GPSLatitude => .GPSLatitudeRef,
            .GPSLongitude => .GPSLongitudeRef,
            .GPSAltitude => .GPSAltitudeRef,
            .GPSDestLatitude => .GPSDestLatitudeRef,
            .GPSDestLongitude => .GPSDestLongitudeRef,
            .GPSDestDistance => .GPSDestDistanceRef,
            .GPSSpeed => .GPSSpeedRef,
            else => null,
        };
        const want = other orelse continue;
        var found: ?*Parsed = null;
        for (items[0..n]) |*o| if (o.tag == want) {
            found = o;
            break;
        };
        if (found == null) for (items[n + 1 ..]) |*o| if (o.tag == want) {
            found = o;
            break;
        };
        const f = found orelse continue;
        switch (entry.tag) {
            .XResolution, .YResolution, .FocalPlaneXResolution, .FocalPlaneYResolution => {
                try entry.value.appendSlice(gpa, " pixels per ");
                try entry.value.appendSlice(gpa, f.value.items);
            },
            .GPSAltitude => {
                if (f.raw.format != .u8 or !f.raw.valid() or f.raw.data.len == 0) continue;
                if (f.raw.data[0] != 0) try entry.value.appendSlice(gpa, " below sea level");
            },
            else => {
                try entry.value.append(gpa, ' ');
                try entry.value.appendSlice(gpa, f.value.items);
            },
        }
    }

    var out: std.ArrayList(Entry) = .empty;
    var orientation: ?u16 = null;
    var have_orientation = false;
    for (items) |e| {
        if (e.tag == .Orientation and !have_orientation) {
            have_orientation = true;
            if (e.raw.format == .u16 and e.raw.valid() and e.raw.count >= 1) orientation = e.raw.u16At(0);
        }
        if (e.tag == .Unknown) continue;
        try out.append(gpa, .{ .name = e.tag.name(), .value = e.value.items });
    }
    return .{ .entries = out.items, .orientation = orientation };
}

fn parseIfd(gpa: Allocator, list: *std.ArrayList(Parsed), tiff: []const u8, offset: usize, le: bool) Allocator.Error!bool {
    if (tiff.len < offset + 2) return false;
    const count = readInt(u16, le, tiff[offset..]);
    const start = offset + 2;
    if (tiff.len < start + @as(usize, count) * 12) return false;
    for (0..count) |i| {
        const e = tiff[start + i * 12 ..][0..12];
        const tag = readInt(u16, le, e[0..]);
        const format: Format = @enumFromInt(readInt(u16, le, e[2..]));
        const n = readInt(u32, le, e[4..]);
        const size = formatSize(switch (format) {
            .unknown, _ => .u8,
            else => format,
        });
        const length = std.math.mul(usize, size, n) catch continue;
        const data: []const u8 = if (length <= 4) e[8..12] else blk: {
            const off: usize = readInt(u32, le, e[8..]);
            if (off > tiff.len or length > tiff.len - off) continue; // (entry skipped)
            break :blk tiff[off..][0..length];
        };
        const raw: Raw = .{ .tag = tag, .format = format, .count = n, .data = data, .le = le };
        const t, const kind = lookup(tag);
        var w: Writer = .{ .gpa = gpa };
        if (!try readable(&w, kind, raw)) w.list.clearRetainingCapacity();
        try list.append(gpa, .{ .tag = t, .raw = raw, .value = w.list });
    }
    return true;
}

/// The TIFF structure: the whole file for a TIFF, the APP1 Exif payload of
/// a JPEG (rexif's file-type detection and marker walk).
fn findTiff(buf: []const u8) ?[]const u8 {
    if (buf.len < 11) return null;
    if (std.mem.startsWith(u8, buf, "II\x2a\x00") or std.mem.startsWith(u8, buf, "MM\x00\x2a")) return buf;
    if (!std.mem.startsWith(u8, buf, &.{ 0xff, 0xd8, 0xff })) return null;
    if (!std.mem.eql(u8, buf[6..11], "JFIF\x00") and !std.mem.eql(u8, buf[6..11], "Exif\x00")) return null;
    var offset: usize = 2;
    while (offset < buf.len) {
        if (buf.len < offset + 4) return null;
        const marker = std.mem.readInt(u16, buf[offset..][0..2], .big);
        if (marker < 0xff00) return null;
        offset += 2;
        const size: usize = std.mem.readInt(u16, buf[offset..][0..2], .big);
        if (size < 2 or buf.len < offset + size) return null;
        if (marker == 0xffe1) {
            if (size < 8) return null;
            if (!std.mem.eql(u8, buf[offset + 2 ..][0..6], "Exif\x00\x00")) return null;
            return buf[offset + 8 ..][0 .. size - 8];
        }
        if (marker == 0xffda) return null;
        offset += size;
    }
    return null;
}

test "exif: with-exif.jpg-like structure" {
    // A big-endian TIFF with Orientation=5, XResolution 72/1, ResolutionUnit=2.
    var t: [128]u8 = @splat(0);
    @memcpy(t[0..8], "MM\x00\x2a\x00\x00\x00\x08");
    std.mem.writeInt(u16, t[8..10], 3, .big);
    const entries = [_][4]u32{ .{ 0x0112, 3, 1, 5 << 16 }, .{ 0x011a, 5, 1, 50 }, .{ 0x0128, 3, 1, 2 << 16 } };
    for (entries, 0..) |e, i| {
        const p = t[10 + i * 12 ..];
        std.mem.writeInt(u16, p[0..2], @intCast(e[0]), .big);
        std.mem.writeInt(u16, p[2..4], @intCast(e[1]), .big);
        std.mem.writeInt(u32, p[4..8], e[2], .big);
        std.mem.writeInt(u32, p[8..12], e[3], .big);
    }
    std.mem.writeInt(u32, t[50..54], 72, .big);
    std.mem.writeInt(u32, t[54..58], 1, .big);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const exif = (try parse(arena.allocator(), &t)).?;
    try std.testing.expectEqual(@as(?u16, 5), exif.orientation);
    try std.testing.expectEqualStrings("Unknown (0112=5)", exif.get("Orientation").?);
    try std.testing.expectEqualStrings("72 pixels per in", exif.get("X Resolution").?);
    try std.testing.expectEqualStrings("in", exif.get("Resolution Unit").?);
}
