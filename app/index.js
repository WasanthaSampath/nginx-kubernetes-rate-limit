const express = require('express');
const os = require('os');

const app = express();
const PORT = process.env.PORT || 3000;
const POD_NAME = process.env.POD_NAME || os.hostname();

let requestCount = 0;

app.get('/', (req, res) => {
  requestCount++;
  res.json({
    pod: POD_NAME,
    hostname: os.hostname(),
    timestamp: new Date().toISOString(),
    requestCount,
  });
});

app.get('/health', (req, res) => {
  res.json({ status: 'ok' });
});

app.listen(PORT, () => {
  console.log(`App listening on port ${PORT} — pod: ${POD_NAME}`);
});
