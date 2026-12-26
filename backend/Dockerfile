FROM python:3.12-slim

WORKDIR /app

COPY requirements.txt .
# pip has done its job once the packages are in. The copy in the base image has a
# known security problem and nothing uses it while running, so it goes.
RUN pip install --no-cache-dir -r requirements.txt \
    && python -m pip uninstall -y pip \
    && rm -rf "$(python -c 'import ensurepip, os; print(os.path.dirname(ensurepip.__file__))')"

COPY app ./app

EXPOSE 8000
