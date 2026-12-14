#![forbid(unsafe_code)]

use onlychat_chunk_diff::{diff_chunks as core_diff_chunks, split_chunks as core_split_chunks, Chunk, DiffChunk, PrevChunk};
use pyo3::prelude::*;
use pyo3::types::{PyDict, PyList};

fn chunk_to_pydict<'py>(py: Python<'py>, c: &Chunk) -> PyResult<Bound<'py, PyDict>> {
    let d = PyDict::new(py);
    d.set_item("index", c.index)?;
    d.set_item("start", c.start)?;
    d.set_item("end", c.end)?;
    d.set_item("heading", &c.heading)?;
    d.set_item("sha256", &c.sha256)?;
    d.set_item("charCount", c.char_count)?;
    d.set_item("preview", &c.preview)?;
    Ok(d)
}

fn diff_chunk_to_pydict<'py>(py: Python<'py>, c: &DiffChunk) -> PyResult<Bound<'py, PyDict>> {
    let d = PyDict::new(py);
    d.set_item("index", c.index)?;
    d.set_item("start", c.start)?;
    d.set_item("end", c.end)?;
    d.set_item("heading", &c.heading)?;
    d.set_item("sha256", &c.sha256)?;
    d.set_item("charCount", c.char_count)?;
    d.set_item("preview", &c.preview)?;
    d.set_item("status", c.status)?;
    d.set_item("updatedAt", c.updated_at)?;
    Ok(d)
}

#[pyfunction]
#[pyo3(signature = (text, chunk_size = 1000))]
fn split_chunks<'py>(py: Python<'py>, text: &str, chunk_size: usize) -> PyResult<Bound<'py, PyList>> {
    let chunks = core_split_chunks(text, chunk_size);
    let out = PyList::empty(py);
    for c in &chunks {
        out.append(chunk_to_pydict(py, c)?)?;
    }
    Ok(out)
}

#[pyfunction]
fn diff_chunks<'py>(
    py: Python<'py>,
    prev_chunks: &Bound<'py, PyList>,
    body: &str,
    now_ms: i64,
) -> PyResult<(Bound<'py, PyList>, Bound<'py, PyList>, usize)> {
    let mut prev_vec = Vec::with_capacity(prev_chunks.len());
    for item in prev_chunks.iter() {
        if let Ok(d) = item.cast::<PyDict>() {
            let index: i64 = match d.get_item("index")? {
                Some(v) => v.extract().unwrap_or(-1),
                None => -1,
            };
            let sha256: String = match d.get_item("sha256")? {
                Some(v) if !v.is_none() => v.extract().unwrap_or_default(),
                _ => String::new(),
            };
            let char_count: usize = match d.get_item("charCount")? {
                Some(v) if !v.is_none() => v.extract().unwrap_or(0),
                _ => 0,
            };
            let updated_at: Option<i64> = match d.get_item("updatedAt")? {
                Some(v) if !v.is_none() => v.extract().ok(),
                _ => None,
            };
            prev_vec.push(PrevChunk {
                index,
                sha256,
                char_count,
                updated_at,
            });
        }
    }

    let res = core_diff_chunks(&prev_vec, body, now_ms);
    let updated_list = PyList::empty(py);
    for c in &res.updated {
        updated_list.append(diff_chunk_to_pydict(py, c)?)?;
    }
    let changed_list = PyList::empty(py);
    for c in &res.changed {
        changed_list.append(diff_chunk_to_pydict(py, c)?)?;
    }
    Ok((updated_list, changed_list, res.delta))
}

#[pymodule]
fn onlychat_chunk_diff_py(m: &Bound<'_, PyModule>) -> PyResult<()> {
    m.add_function(wrap_pyfunction!(split_chunks, m)?)?;
    m.add_function(wrap_pyfunction!(diff_chunks, m)?)?;
    Ok(())
}
