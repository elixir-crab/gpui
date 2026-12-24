use crate::{atoms, gpui};
use rustler::{Binary, NifResult, Term};
use std::sync::Arc;

include!("generated/resources.rs");

#[derive(Clone, Debug)]
pub(crate) enum ImageData {
    Raster(RasterData),
    Ref(String),
}

pub(crate) fn decode_resource_ref(term: Term) -> NifResult<String> {
    let resource = decode_resource_ref_data(term)?;

    gpui_core::resource::validate_raster_ref(&resource.resource_type, &resource.id)
        .map_err(resource_ref_error)?;

    Ok(resource.id)
}

fn resource_ref_error(error: gpui_core::resource::ResourceRefError) -> rustler::Error {
    use gpui_core::resource::ResourceRefError;

    let reason = match error {
        ResourceRefError::UnsupportedType => "unsupported_resource_type",
        ResourceRefError::InvalidId => "invalid_resource_id",
    };
    rustler::Error::Term(Box::new(reason))
}

impl RasterData {
    fn core_raster(self) -> gpui_core::raster::Raster {
        gpui_core::raster::Raster {
            width: self.width,
            height: self.height,
            format: self.format,
            stride: self.stride,
            data: self.data,
        }
    }

    pub(crate) fn validate(&self) -> NifResult<()> {
        gpui_core::raster::Raster {
            width: self.width,
            height: self.height,
            format: self.format.clone(),
            stride: self.stride,
            data: self.data.clone(),
        }
        .validate()
        .map_err(raster_error)
    }

    /// Converts the raster into a GPU-uploadable image. Installed resources do this once,
    /// so every frame that references them reuses one image (and one atlas texture).
    pub(crate) fn into_render_image(self) -> Arc<gpui::RenderImage> {
        use image::{Frame, RgbaImage};

        let width = self.width;
        let height = self.height;
        let mut data = self.core_raster().into_rgba().unwrap_or_default();
        // GPUI uploads frames as BGRA (its own image loader swaps too); rasters are RGBA.
        for pixel in data.as_chunks_mut::<4>().0 {
            pixel.swap(0, 2);
        }
        let image =
            RgbaImage::from_raw(width, height, data).unwrap_or_else(|| RgbaImage::new(1, 1));
        Arc::new(gpui::RenderImage::new(vec![Frame::new(image)]))
    }
}

fn raster_error(error: gpui_core::raster::RasterError) -> rustler::Error {
    use gpui_core::raster::RasterError;

    let reason = match error {
        RasterError::InvalidDimensions => "invalid_raster_dimensions",
        RasterError::UnsupportedFormat => "unsupported_raster_format",
        RasterError::SizeOverflow => "raster_size_overflow",
        RasterError::InvalidStride => "invalid_raster_stride",
        RasterError::InvalidData => "invalid_raster_data",
    };
    rustler::Error::Term(Box::new(reason))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_core_validation_errors_to_nif_errors() {
        let raster = RasterData {
            width: 0,
            height: 1,
            format: "rgba8".to_string(),
            stride: None,
            data: Vec::new(),
        };

        assert!(raster.validate().is_err());
    }

    #[test]
    fn render_images_hold_bgra_pixels_for_either_raster_format() {
        for (format, pixel) in [("rgba8", [10, 20, 30, 40]), ("bgra8", [30, 20, 10, 40])] {
            let image = RasterData {
                width: 1,
                height: 1,
                format: format.to_string(),
                stride: None,
                data: pixel.to_vec(),
            }
            .into_render_image();

            assert_eq!(
                image.as_bytes(0),
                Some([30, 20, 10, 40].as_slice()),
                "{format}"
            );
        }
    }
}
