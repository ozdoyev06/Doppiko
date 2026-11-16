use crate::types::Point;
use anyhow::{Result, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

pub const WIDTH: u32 = 1000;
pub const HEIGHT: u32 = 700;
pub const MAX_SHAPES: usize = 768;
const MAX_DOCUMENT_BYTES: usize = 16_000_000;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Shape {
    pub kind: String,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub points: Vec<Point>,
    pub closed: bool,
    pub fill: Option<[f64; 3]>,
    pub stroke: Option<[f64; 3]>,
    pub stroke_width: f64,
    pub text: String,
    pub font_size: f64,
}

pub fn number(v: Option<&Value>, name: &str, min: f64, max: f64) -> Result<f64> {
    let n = v
        .and_then(Value::as_f64)
        .ok_or_else(|| anyhow::anyhow!("{name} must be a number"))?;
    ensure!(
        n.is_finite() && (min..=max).contains(&n),
        "{name} is outside {min}…{max}"
    );
    Ok(n)
}

pub fn paint(v: Option<&Value>) -> Result<Option<[f64; 3]>> {
    let Some(v) = v else { return Ok(None) };
    let s = v
        .as_str()
        .ok_or_else(|| anyhow::anyhow!("Paint must be #RRGGBB or none"))?;
    if s == "none" {
        return Ok(None);
    }
    ensure!(
        s.len() == 7 && s.starts_with('#') && s[1..].bytes().all(|c| c.is_ascii_hexdigit()),
        "Paint must be #RRGGBB or none"
    );
    let rgb = u32::from_str_radix(&s[1..], 16)?;
    Ok(Some([
        ((rgb >> 16) & 255) as f64 / 255.,
        ((rgb >> 8) & 255) as f64 / 255.,
        (rgb & 255) as f64 / 255.,
    ]))
}

impl Shape {
    pub fn parse(v: &Value) -> Result<Self> {
        let kind = v["type"].as_str().unwrap_or("");
        ensure!(
            ["rect", "ellipse", "path", "text"].contains(&kind),
            "Shape type must be rect, ellipse, path or text"
        );
        let mut fill = paint(v.get("fill"))?;
        let mut stroke = paint(v.get("stroke"))?;
        if kind == "text" && v.get("fill").is_none() {
            fill = Some([22. / 255.; 3]);
        }
        if kind != "text" && v.get("stroke").is_none() && fill.is_none() {
            stroke = Some([22. / 255.; 3]);
        }
        let stroke_width = number(
            v.get("strokeWidth")
                .or_else(|| v.get("lineWidth"))
                .or(Some(&json!(3))),
            "strokeWidth",
            1.,
            12.,
        )?;
        let mut shape = Self {
            kind: kind.into(),
            x: 0.,
            y: 0.,
            width: 0.,
            height: 0.,
            points: vec![],
            closed: true,
            fill,
            stroke,
            stroke_width,
            text: String::new(),
            font_size: 16.,
        };
        if kind == "path" {
            let points = v["points"]
                .as_array()
                .ok_or_else(|| anyhow::anyhow!("Path requires points"))?;
            ensure!((2..=96).contains(&points.len()), "A path needs 2–96 points");
            for p in points {
                let (x, y) = if let Some(pair) = p.as_array() {
                    ensure!(pair.len() == 2, "Point requires x,y");
                    (pair.first(), pair.get(1))
                } else {
                    (p.get("x"), p.get("y"))
                };
                shape.points.push(Point {
                    x: number(x, "point x", 0., WIDTH as f64)?,
                    y: number(y, "point y", 0., HEIGHT as f64)?,
                });
            }
            shape.closed = match v.get("closed") {
                None => false,
                Some(v) => v
                    .as_bool()
                    .ok_or_else(|| anyhow::anyhow!("closed must be boolean"))?,
            };
        } else {
            shape.x = number(v.get("x"), "x", 0., WIDTH as f64)?;
            shape.y = number(v.get("y"), "y", 0., HEIGHT as f64)?;
            if kind == "text" {
                shape.text = v["text"].as_str().unwrap_or("").to_string();
                ensure!(
                    !shape.text.trim().is_empty()
                        && shape.text.chars().count() <= 240
                        && shape.text.split('\n').count() <= 6
                        && !shape.text.chars().any(|c| c.is_control() && c != '\n'),
                    "Text needs 1–240 printable characters, at most six lines"
                );
                shape.font_size =
                    number(v.get("fontSize").or(Some(&json!(24))), "fontSize", 8., 96.)?;
                ensure!(
                    shape.x < WIDTH as f64 && shape.y + shape.font_size <= HEIGHT as f64,
                    "Text must start inside canvas"
                );
                shape.width = WIDTH as f64 - shape.x;
                shape.height = HEIGHT as f64 - shape.y;
            } else {
                shape.width = number(v.get("width"), "width", 0.5, WIDTH as f64)?;
                shape.height = number(v.get("height"), "height", 0.5, HEIGHT as f64)?;
                ensure!(
                    shape.x + shape.width <= WIDTH as f64
                        && shape.y + shape.height <= HEIGHT as f64,
                    "Shape must remain inside 1000×700 canvas"
                );
            }
        }
        ensure!(
            shape.fill.is_some() || shape.stroke.is_some(),
            "A shape needs visible paint"
        );
        Ok(shape)
    }
}

pub fn parse_batch(v: &Value, allow_empty: bool) -> Result<Vec<Shape>> {
    let values = v
        .as_array()
        .ok_or_else(|| anyhow::anyhow!("shapes must be an array"))?;
    ensure!(
        values.len() <= 48 && (allow_empty || !values.is_empty()),
        "Use 1–48 shapes per complete batch"
    );
    values.iter().map(Shape::parse).collect()
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Document {
    pub open: bool,
    pub id: String,
    pub title: String,
    pub shapes: Vec<Shape>,
    pub revision: u64,
    history: Vec<(String, Vec<Shape>)>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct StoredDocument {
    version: u32,
    document: Document,
}
fn validate_title(title: &str) -> Result<()> {
    ensure!(
        !title.trim().is_empty()
            && title.chars().count() <= 80
            && !title.chars().any(char::is_control),
        "Invalid saved drawing title"
    );
    Ok(())
}
fn validate_shapes(shapes: &[Shape]) -> Result<()> {
    ensure!(
        shapes.len() <= MAX_SHAPES,
        "Saved drawing has too many shapes"
    );
    for shape in shapes {
        let paint = |color: Option<[f64; 3]>| -> Result<String> {
            if let Some(c) = color {
                ensure!(
                    c.iter().all(|v| v.is_finite() && (0.0..=1.).contains(v)),
                    "Invalid saved paint"
                );
                Ok(format!(
                    "#{:02X}{:02X}{:02X}",
                    (c[0] * 255.).round() as u8,
                    (c[1] * 255.).round() as u8,
                    (c[2] * 255.).round() as u8
                ))
            } else {
                Ok("none".into())
            }
        };
        // Reuse the production parser for every geometry/text/path bound. The
        // archived floating paint values are checked and retained exactly.
        let parsed = Shape::parse(
            &json!({"type":shape.kind,"x":shape.x,"y":shape.y,"width":shape.width,"height":shape.height,"points":shape.points,"closed":shape.closed,"fill":paint(shape.fill)?,"stroke":paint(shape.stroke)?,"strokeWidth":shape.stroke_width,"text":shape.text,"fontSize":shape.font_size}),
        )?;
        ensure!(
            parsed.kind == shape.kind
                && parsed.x == shape.x
                && parsed.y == shape.y
                && parsed.width == shape.width
                && parsed.height == shape.height
                && parsed.points == shape.points
                && parsed.closed == shape.closed
                && parsed.stroke_width == shape.stroke_width
                && parsed.text == shape.text
                && parsed.font_size == shape.font_size,
            "Saved shape is not a canonical bounded shape"
        );
    }
    Ok(())
}
impl Document {
    pub fn load(path: &std::path::Path) -> Result<Option<Self>> {
        match std::fs::symlink_metadata(path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e.into()),
            Ok(_) => {}
        }
        let bytes = crate::storage::bounded_read(path, MAX_DOCUMENT_BYTES as u64)?;
        let stored: StoredDocument = serde_json::from_slice(&bytes)?;
        ensure!(stored.version == 1, "Unsupported saved drawing version");
        stored.document.validate()?;
        Ok(Some(stored.document))
    }
    pub fn save(&self, path: &std::path::Path) -> Result<()> {
        // Retain the newest undo states within a strict file-size bound. This
        // avoids producing an archive that our bounded reader cannot reopen.
        let mut document = self.clone();
        document.history.clear();
        let mut size = serde_json::to_vec(&StoredDocument {
            version: 1,
            document: document.clone(),
        })?
        .len();
        ensure!(
            size <= MAX_DOCUMENT_BYTES,
            "Drawing exceeds its storage bound"
        );
        for entry in self.history.iter().rev().take(32) {
            let length = serde_json::to_vec(entry)?.len() + 1;
            if size + length > MAX_DOCUMENT_BYTES {
                break;
            }
            size += length;
            document.history.insert(0, entry.clone());
        }
        document.validate()?;
        let bytes = serde_json::to_vec(&StoredDocument {
            version: 1,
            document,
        })?;
        ensure!(
            bytes.len() <= MAX_DOCUMENT_BYTES,
            "Drawing exceeds its storage bound"
        );
        crate::storage::atomic_bytes(path, &bytes)
    }
    fn validate(&self) -> Result<()> {
        ensure!(self.open && self.revision > 0, "Saved drawing is not open");
        uuid::Uuid::parse_str(&self.id)?;
        validate_title(&self.title)?;
        validate_shapes(&self.shapes)?;
        ensure!(
            self.history.len() <= 32,
            "Saved drawing undo history is too large"
        );
        for (title, shapes) in &self.history {
            validate_title(title)?;
            validate_shapes(shapes)?;
        }
        Ok(())
    }
    fn remember(&mut self) {
        self.history.push((self.title.clone(), self.shapes.clone()));
        if self.history.len() > 32 {
            self.history.remove(0);
        }
    }
    pub fn apply(&mut self, args: &Value) -> Result<bool> {
        let action = args["action"].as_str().unwrap_or("");
        if action != "create" {
            ensure!(self.open, "Create a drawing workspace first");
        }
        let changed = match action {
            "create" => {
                let shapes = parse_batch(args.get("shapes").unwrap_or(&json!([])), true)?;
                let supplied = args
                    .get("title")
                    .and_then(Value::as_str)
                    .unwrap_or("Drawing");
                ensure!(
                    supplied.chars().count() <= 80,
                    "Title must have at most 80 characters"
                );
                let title: String = supplied.chars().filter(|c| !c.is_control()).collect();
                let title = if title.trim().is_empty() {
                    "Drawing".to_string()
                } else {
                    title.trim().to_string()
                };
                let changed = !self.open || self.title != title || self.shapes != shapes;
                if changed {
                    if self.open {
                        self.remember();
                    } else {
                        self.id = uuid::Uuid::new_v4().to_string();
                    }
                    self.title = title;
                    self.shapes = shapes;
                    self.open = true;
                }
                changed
            }
            "add" => {
                let shapes = parse_batch(&args["shapes"], false)?;
                ensure!(
                    self.shapes.len() + shapes.len() <= MAX_SHAPES,
                    "Drawing supports at most 768 shapes"
                );
                self.remember();
                self.shapes.extend(shapes);
                true
            }
            "clear" if !self.shapes.is_empty() => {
                self.remember();
                self.shapes.clear();
                true
            }
            "clear" | "inspect" | "reveal" => false,
            "undo" => {
                if let Some((title, shapes)) = self.history.pop() {
                    self.title = title;
                    self.shapes = shapes;
                    true
                } else {
                    false
                }
            }
            _ => bail!("Canvas action must be create, add, clear, undo, inspect or reveal"),
        };
        if changed {
            self.revision = self
                .revision
                .checked_add(1)
                .ok_or_else(|| anyhow::anyhow!("Drawing revision exhausted"))?;
        }
        Ok(changed)
    }
    pub fn state(&self) -> Value {
        json!({"width": WIDTH,"height": HEIGHT,"shapeCount": self.shapes.len(),"revision": self.revision,
            "document_id": self.id,"surface": format!("canvas:{}",self.id),
            "title": self.title,"undoAvailable": !self.history.is_empty(),"saved": false,
            "verificationImageSource": "canvas_document"})
    }
}

pub fn schema() -> Value {
    json!({"type":"function","name":"canvas_action","description":"Create original artwork in an owned native 1000×700 document, top-left coordinates. Start with 8–12 coherent shapes and add detail in complete batches. rect/ellipse use x,y,width,height; path points may be [x,y] or objects, closed optional; text uses x,y,text,fontSize. Paint #RRGGBB or none. inspect returns the exact current document PNG even when hidden; reveal restores the window without changing art. No file is exported automatically; the user saves via Save PNG.","parameters":{"type":"object","properties":{"action":{"type":"string","enum":["create","add","clear","undo","inspect","reveal"]},"title":{"type":"string","maxLength":80},"shapes":{"type":"array","maxItems":48,"items":{"type":"object","properties":{"type":{"type":"string","enum":["rect","ellipse","path","text"]},"x":{"type":"number"},"y":{"type":"number"},"width":{"type":"number"},"height":{"type":"number"},"points":{"type":"array","items":{"type":"object","properties":{"x":{"type":"number"},"y":{"type":"number"}},"required":["x","y"],"additionalProperties":false}},"closed":{"type":"boolean"},"fill":{"type":"string"},"stroke":{"type":"string"},"strokeWidth":{"type":"number"},"text":{"type":"string"},"fontSize":{"type":"number"}},"required":["type"],"additionalProperties":false}}},"required":["action"],"additionalProperties":false}})
}

#[cfg(test)]
mod tests {
    use super::*;
    fn rect() -> Value {
        json!({"type":"rect","x":10,"y":20,"width":120,"height":80,"fill":"#F3A65C"})
    }
    #[test]
    fn autosave_reopen_can_append_and_undo_without_recreating_the_document() {
        let directory =
            std::env::temp_dir().join(format!("doppiko-canvas-save-{}", uuid::Uuid::new_v4()));
        let path = directory.join("canvas-document.json");
        let mut document = Document::default();
        document
            .apply(&json!({"action":"create","title":"Saved native drawing","shapes":[rect()]}))
            .unwrap();
        let first = document.shapes.clone();
        document.apply(&json!({"action":"add","shapes":[{"type":"text","x":80,"y":200,"text":"Preserve exact vector art","fontSize":28}]})).unwrap();
        document.save(&path).unwrap();
        let mut reopened = Document::load(&path).unwrap().unwrap();
        assert_eq!(reopened.id, document.id);
        assert_eq!(reopened.revision, document.revision);
        assert_eq!(reopened.shapes, document.shapes);
        reopened.apply(&json!({"action":"undo"})).unwrap();
        assert_eq!(reopened.shapes, first);
        assert!(reopened.revision > document.revision);
        reopened
            .apply(&json!({"action":"add","shapes":[rect()]}))
            .unwrap();
        reopened.save(&path).unwrap();
        assert_eq!(Document::load(&path).unwrap().unwrap().shapes.len(), 2);
        let mut invalid: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        invalid["document"]["shapes"][0]["x"] = json!(1001);
        crate::storage::atomic_json(&path, &invalid).unwrap();
        assert!(Document::load(&path).is_err());
        std::fs::remove_dir_all(directory).unwrap();
    }
    #[test]
    fn rejects_invalid_batch_atomically() {
        let mut d = Document::default();
        d.apply(&json!({"action":"create","shapes":[rect()]}))
            .unwrap();
        let old = d.shapes.clone();
        let revision = d.revision;
        assert!(
            d.apply(&json!({"action":"add","shapes":[rect(),{"type":"rect","x":true}]}))
                .is_err()
        );
        assert_eq!(d.shapes, old);
        assert_eq!(d.revision, revision);
    }
    #[test]
    fn undo_and_nonmutating_inspection_keep_revision_meaningful() {
        let mut d = Document::default();
        d.apply(&json!({"action":"create","shapes":[rect()]}))
            .unwrap();
        d.apply(&json!({"action":"inspect"})).unwrap();
        d.apply(&json!({"action":"reveal"})).unwrap();
        assert_eq!(d.revision, 1);
        d.apply(&json!({"action":"clear"})).unwrap();
        d.apply(&json!({"action":"clear"})).unwrap();
        assert_eq!(d.revision, 2);
        d.apply(&json!({"action":"undo"})).unwrap();
        assert_eq!(d.revision, 3);
        assert_eq!(d.shapes.len(), 1);
    }
    #[test]
    fn geometry_and_paint_stay_bounded() {
        for change in [
            json!({"x":950}),
            json!({"height":0}),
            json!({"fill":"red"}),
            json!({"strokeWidth":13}),
        ] {
            let mut shape = rect();
            for (k, v) in change.as_object().unwrap() {
                shape[k] = v.clone();
            }
            assert!(Shape::parse(&shape).is_err());
        }
        assert!(
            Shape::parse(&json!({"type":"text","x":0,"y":680,"fontSize":48,"text":"Hello"}))
                .is_err()
        );
    }
}
