const zafi = @import("zafi");
const Size = zafi.Size;

pub const ImageContext = struct {
    width: f32,
    height: f32,
};

pub fn image_measure_function(
    known_dimensions: Size(?f32),
    image_context: *const ImageContext,
) Size(f32) {
    if (known_dimensions.width) |width| {
        if (known_dimensions.height) |height| {
            return .{ .width = width, .height = height };
        }
        return .{ .width = width, .height = (width / image_context.width) * image_context.height };
    }
    if (known_dimensions.height) |height| {
        return .{ .width = (height / image_context.height) * image_context.width, .height = height };
    }
    return .{ .width = image_context.width, .height = image_context.height };
}
